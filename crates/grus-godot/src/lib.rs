use std::collections::HashMap;

use bevy::prelude::*;
use godot::builtin::{
    Color as GodotColor, GString, PackedByteArray, PackedInt32Array, VarDictionary, Vector2,
};
use godot::classes::{Engine, INode, Node, Node3D, SceneTree};
use godot::prelude::*;
use godot_bevy::BevyApp;
use godot_bevy::prelude::*;
use grus_sim::catalog::{
    CombatSpec, Cost, MAX_BUILDERS_PER_SITE, REINFORCEMENT_MAX_STEP, ROOM_SLOTS_PER_LEVEL,
    ResourceKind, RoomKind, RoomSpec, building_spec, excavation_cost_and_seconds, health_at_step,
    reinforcement_cost, room_spec, unit_spec,
};
use grus_sim::{
    ANALYZE_COST, ANALYZE_RESEARCH_GAIN, BASE_GATHER_RATE, Building, BuildingId, BuildingIndex,
    BuildingKind, CARRY_LIMIT, Carry, CombatEvent, CombatEventTotal, CombatEvents, CombatTarget,
    CommandResult, ConstructionState, EntryZone, FURNACE_COAL_PER_SECOND, Footprint, GridMap,
    GridPos, Health, HeatState, LastRouteReject, LostGates, MAP_HEIGHT, MAP_WIDTH, MapFixture,
    MatchPhase, MatchSession, MoveOrder, PlayerCommand, ProductionJob, ProductionKind,
    ProductionQueue, RESEARCH_BASE_PER_SECOND, RESEARCH_TARGET_POINTS, RESEARCH_WAVE_BOOST_PERCENT,
    RESOURCES, RUINS, RallyPoint, RejectReason, ResourceId, ResourceIndex, ResourceSource,
    SIM_STEP_SECONDS, SimPosition, TeamEconomy, TeamId, Underground, Unit, UnitCommand,
    UnitCommandKind, UnitId, UnitIndex, UnitKind, VisibilityMap, WAVE_INTERVAL_SECONDS,
    WAVE_PREPARATION_SECONDS, WaveState, WorkerTask, active_phase, apply_player_command,
    benchmark_building_count, builder_counts, clear_match_world, explore_area, explored_by,
    extend_with_benchmark_workload, gameplay_active, idle_worker_ids, is_dropoff, live_alien_ids,
    next_wave_roster, population_cap, population_used, produces, refresh_visibility,
    reinforcement_step, research_points, research_rate, resolve_target, seed_skirmish,
    seed_survival, set_paused, start_match, starting_city_area, step_tick, surface_efficiency,
    survival_building_count, target_eligible, unlock_points, validate_placement, visible_to,
};

#[cfg(feature = "e2e")]
mod e2e;
#[cfg(test)]
mod i18n_coverage;
mod message;

use message::{Message, Phrase};

#[derive(Default, Resource)]
struct PendingCommands(Vec<PendingCommand>);

struct PendingCommand {
    command: PlayerCommand,
    placement_request_id: Option<i64>,
}

#[derive(Default, Resource)]
struct PlacementCommandResults(HashMap<i64, PlacementCommandResult>);

struct PlacementCommandResult {
    accepted: bool,
    message: Message,
}

/// Monotonic count of applied fixed ticks: the cheap polling handle the
/// underground panel diffs against so it rebuilds its snapshot once per
/// tick instead of once per rendered frame. Bridge-owned — the sim takes
/// only a `seconds` delta and tracks no tick counter of its own.
#[derive(Default, Resource)]
struct SimTick(u64);

/// Flat `[x, y, ...]` payload behind `lost_gate_cells`, kept engine-free so
/// the bridge unit test can drive the exact wire order without Godot.
fn lost_gate_cells_payload(world: &World) -> Vec<i32> {
    world
        .get_resource::<LostGates>()
        .map(|lost| lost.0.iter().flat_map(|cell| [cell.x, cell.y]).collect())
        .unwrap_or_default()
}

#[derive(Resource)]
struct CommandFeedback {
    revision: u64,
    message: Message,
    last_reject_code: Option<RejectReason>,
}

/// Frame-scoped presentation queue for combat cosmetics. `step_combat`
/// keeps `CombatEvents` current-tick-only by design, but GDScript drains
/// once per rendered frame — at high sim speed several fixed ticks land in
/// one frame, so a per-frame read of the per-tick buffer drops every strike
/// but the last tick's. `stage_combat_events` moves each tick's buffer here
/// right after `step_tick`; `drain_combat_events` reads this queue.
#[derive(Default, Resource)]
struct StagedCombatEvents(Vec<CombatEvent>);

/// Backstop bound on the staged queue: cosmetics are droppable (unlike the
/// authoritative `CombatEventTotal`), so a scene that stops draining while
/// Playing sheds the oldest events rather than growing without bound.
const STAGED_COMBAT_EVENTS_CAP: usize = 4096;

impl Default for CommandFeedback {
    fn default() -> Self {
        Self {
            revision: 0,
            message: Phrase::new("Ready").into(),
            last_reject_code: None,
        }
    }
}

#[derive(Component)]
struct ViewMetaInitialized;

/// Quantized construction view steps: 5% bands (`0..=19` while unfinished,
/// `20` = 1.0 on completion).
const CONSTRUCTION_PROGRESS_STEPS: u8 = 20;

/// Last state dispatched to a building view; absent until its first successful dispatch.
#[derive(Component, Debug, Clone, Copy, PartialEq, Eq)]
struct BuildingLastViewState {
    complete: bool,
    cold: bool,
    progress_step: u8,
    building: bool,
}

/// Last work state dispatched to a Worker view: the world x of the source or
/// construction site it is working on, `None` while not working. Absent
/// until its first successful dispatch.
#[derive(Component, Debug, Clone, Copy, PartialEq)]
struct WorkerLastViewState {
    target_x: Option<f32>,
}

#[derive(Component)]
struct GameplayViewRequested;

#[derive(GodotClass)]
#[class(base=Node)]
struct GrusBridgeNode {
    base: Base<Node>,
    /// Last fog payload handed to GDScript, keyed by its Team-1 visibility
    /// revision: the fog overlay, ruins and minimap all fetch per revision
    /// change, and rebuilding the 49k-cell payload once per consumer is pure
    /// waste. `VarDictionary` is refcounted, so the cache hit clones a
    /// handle, not the payload.
    visibility_cache: Option<(i64, VarDictionary)>,
    /// Monotonic ticket counter behind `next_placement_request_id`; node
    /// state outlives a controller reload, so ids stay unique while their
    /// results remain pending.
    next_placement_request_id: i64,
}

#[godot_api]
impl INode for GrusBridgeNode {
    fn init(base: Base<Node>) -> Self {
        Self {
            base,
            visibility_cache: None,
            next_placement_request_id: 1,
        }
    }
}

#[godot_api]
impl GrusBridgeNode {
    #[func]
    fn move_units(&self, packed_ids: PackedInt32Array, target: Vector2) -> bool {
        let units = decode_unit_ids(&packed_ids);
        if units.is_empty() {
            return false;
        }

        queue_command(
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units,
                kind: UnitCommandKind::Move {
                    target: Vec2::new(target.x, target.y),
                },
            }),
            None,
        )
    }

    #[func]
    fn attack_units(
        &self,
        packed_ids: PackedInt32Array,
        target_kind: GString,
        target_id: i32,
    ) -> bool {
        let units = decode_unit_ids(&packed_ids);
        let Some(target) = parse_target_kind(&target_kind, target_id) else {
            return false;
        };
        if units.is_empty() {
            return false;
        }
        queue_command(
            PlayerCommand::Attack {
                issuer: TeamId(1),
                units,
                target,
            },
            None,
        )
    }

    #[func]
    fn attack_move_units(&self, packed_ids: PackedInt32Array, target: Vector2) -> bool {
        let units = decode_unit_ids(&packed_ids);
        if units.is_empty() {
            return false;
        }
        queue_command(
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units,
                kind: UnitCommandKind::AttackMove {
                    target: Vec2::new(target.x, target.y),
                },
            }),
            None,
        )
    }

    #[func]
    fn stop_units(&self, packed_ids: PackedInt32Array) -> bool {
        let units = decode_unit_ids(&packed_ids);
        if units.is_empty() {
            return false;
        }

        queue_command(
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units,
                kind: UnitCommandKind::Stop,
            }),
            None,
        )
    }

    #[func]
    fn gather(&self, packed_workers: PackedInt32Array, source_id: i32) -> bool {
        let workers = decode_unit_ids(&packed_workers);
        if workers.is_empty() {
            return false;
        }
        let Ok(source) = u32::try_from(source_id) else {
            return false;
        };
        queue_command(
            PlayerCommand::Gather {
                issuer: TeamId(1),
                workers,
                source: ResourceId(source),
            },
            None,
        )
    }

    #[func]
    fn place_building(&self, kind: GString, anchor_x: i32, anchor_y: i32) -> bool {
        queue_place_building(&kind, anchor_x, anchor_y, None)
    }

    /// Queue a building placement and retain its authoritative result until
    /// the requesting presentation code consumes it. The shared feedback
    /// surface only keeps the latest result per fixed tick, so this separate
    /// ticket prevents another command from masking this placement's result.
    #[func]
    fn place_building_request(
        &self,
        kind: GString,
        anchor_x: i32,
        anchor_y: i32,
        request_id: i64,
    ) -> bool {
        request_id > 0 && queue_place_building(&kind, anchor_x, anchor_y, Some(request_id))
    }

    /// Placement request tickets handed to GDScript callers. The counter
    /// lives on this autoload node — the same lifetime as the world-side
    /// results map — so a reloaded controller cannot reuse an id whose
    /// result is still pending there.
    #[func]
    fn next_placement_request_id(&mut self) -> i64 {
        let id = self.next_placement_request_id;
        self.next_placement_request_id += 1;
        id
    }

    /// Consume one request-scoped placement result. An empty dictionary means
    /// the fixed-step command has not completed yet.
    #[func]
    fn take_placement_command_result(&mut self, request_id: i64) -> VarDictionary {
        let Some(mut app_node) = bevy_app_singleton() else {
            return VarDictionary::new();
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return VarDictionary::new();
        };
        let Some(mut results) = app
            .world_mut()
            .get_resource_mut::<PlacementCommandResults>()
        else {
            return VarDictionary::new();
        };
        let Some(result) = results.0.remove(&request_id) else {
            return VarDictionary::new();
        };
        let mut dict = VarDictionary::new();
        dict.set("complete", true);
        dict.set("accepted", result.accepted);
        dict.set(
            "feedback",
            &GString::from(result.message.to_string().as_str()),
        );
        dict.set("message", &result.message.to_array());
        dict
    }

    #[func]
    fn resume_construction(&self, packed_ids: PackedInt32Array, building_id: i32) -> bool {
        let workers = decode_unit_ids(&packed_ids);
        let Ok(building) = u32::try_from(building_id) else {
            return false;
        };
        if workers.is_empty() {
            return false;
        }
        queue_command(
            PlayerCommand::ResumeConstruction {
                issuer: TeamId(1),
                workers,
                building: BuildingId(building),
            },
            None,
        )
    }

    #[func]
    fn enqueue_unit(&self, building_id: i32, kind: GString) -> bool {
        let Some(kind) = parse_unit_kind(&kind) else {
            return false;
        };
        let Ok(building) = u32::try_from(building_id) else {
            return false;
        };
        queue_command(
            PlayerCommand::EnqueueUnit {
                issuer: TeamId(1),
                building: BuildingId(building),
                kind,
            },
            None,
        )
    }

    #[func]
    fn set_rally(&self, building_id: i32, target_x: i32, target_y: i32) -> bool {
        let Ok(building) = u32::try_from(building_id) else {
            return false;
        };
        queue_command(
            PlayerCommand::SetRally {
                issuer: TeamId(1),
                building: BuildingId(building),
                target: GridPos::new(target_x, target_y),
            },
            None,
        )
    }

    /// Queue one Analyze conversion on the issuer's Research Center. Like
    /// every other gameplay order it just enters the pending queue: the
    /// sim's normal accept/reject path reports `InsufficientResources` (or
    /// any validation failure) through the shared feedback revision/text
    /// and `last_reject_code`.
    #[func]
    fn analyze(&self, building_id: i32) -> bool {
        let Ok(building) = u32::try_from(building_id) else {
            return false;
        };
        queue_command(
            PlayerCommand::Analyze {
                issuer: TeamId(1),
                building: BuildingId(building),
            },
            None,
        )
    }

    /// Queue one paid excavation — the global underground panel action with
    /// no building argument: the Research Center is the uniquely seeded core
    /// and the sim's validation owns its liveness, affordability and the
    /// single-dig rule; rejections surface through the shared feedback
    /// revision/text like every other order.
    #[func]
    fn excavate(&self) -> bool {
        queue_command(PlayerCommand::Excavate { issuer: TeamId(1) }, None)
    }

    /// Queue one city-wide Wall/Gate reinforcement purchase — the global
    /// panel action with no argument: the sim's validation owns the Team-1
    /// gate, the past-the-last gate and affordability, and rejections
    /// surface through the shared feedback revision/text like every other
    /// order.
    #[func]
    fn reinforce(&self) -> bool {
        queue_command(PlayerCommand::Reinforce { issuer: TeamId(1) }, None)
    }

    /// Queue one room placement in a completed level's slot. The kind name
    /// parses from the same catalogue wire names `RoomKind::ALL` defines;
    /// negative level/slot reject at the bridge, every remaining rule
    /// (bounds, occupancy, min-level, funds) in the sim.
    #[func]
    fn build_room(&self, level: i32, slot: i32, kind: GString) -> bool {
        let Some(command) = parse_build_room_command(level, slot, &kind.to_string()) else {
            return false;
        };
        queue_command(command, None)
    }

    #[func]
    fn reset_fixture(&mut self) -> bool {
        let Some(mut app_node) = bevy_app_singleton() else {
            return false;
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return false;
        };

        reset_fixture_world(app.world_mut());
        // A fresh map can reuse a revision the bridge already cached from
        // the previous match (both boot at 1), and the cached payload would
        // then outlive the reset — drop it so the next fetch rebuilds from
        // the reseeded map.
        self.visibility_cache = None;
        true
    }

    /// Session phase for the overlay: `phase` is one of
    /// "Start"/"Playing"/"Paused"/"Result"; `winner_team` is the winning
    /// TeamId once Result, else -1.
    #[func]
    fn session_snapshot(&self) -> VarDictionary {
        with_app(|app| {
            let phase = active_phase(app.world());
            let mut dict = VarDictionary::new();
            dict.set(
                "phase",
                &GString::from(match phase {
                    MatchPhase::Start => "Start",
                    MatchPhase::Playing => "Playing",
                    MatchPhase::Paused => "Paused",
                    MatchPhase::Result(_) => "Result",
                }),
            );
            dict.set(
                "winner_team",
                match phase {
                    MatchPhase::Result(result) => i64::from((result.0).0),
                    _ => -1,
                },
            );
            dict
        })
        .unwrap_or_default()
    }

    /// Read-only wave state for smoke assertions and the HUD/minimap. Zone
    /// names and fixture anchors are present only during the 30-second
    /// warning; individual alien positions remain behind normal fog views.
    /// `timer_total_seconds` is the current interval's full Rust duration
    /// (first preparation, then the regular wave interval) so the HUD ring
    /// can render `seconds_remaining / timer_total_seconds`. `next_roster`
    /// is `[{kind, count}]`, weakest first and only the kinds that come: what
    /// the next wave would spawn if it launched now.
    #[func]
    fn wave_snapshot(&self) -> VarDictionary {
        with_app(|app| wave_snapshot_dict(app.world())).unwrap_or_default()
    }

    /// Live research state for the HUD, read once per frame: `points` is
    /// Team 1's monotonic banked total, `rate_per_second` is the same
    /// heat-scaled rate `step_research` advances by (so the HUD estimate
    /// can never diverge from progression), and `eta_seconds` is the live
    /// remaining/rate estimate — `0` exactly at the target. Read-only in
    /// every session phase: a frozen or settled match still reports its
    /// banked points and the would-be rate, so non-Playing screens stay
    /// numeric and stable.
    #[func]
    fn research_snapshot(&self) -> VarDictionary {
        with_app(|app| {
            let (points, rate, eta) = research_fields(app.world());
            let mut dict = VarDictionary::new();
            dict.set("points", points);
            dict.set("rate_per_second", rate);
            dict.set("eta_seconds", eta);
            dict
        })
        .unwrap_or_default()
    }

    /// Read-only dynamic underground state for the Tab panel, safe in every
    /// session phase and before any fixture exists: completed depth, the
    /// dig's target/progress/remaining plus the Rust-computed next-level
    /// price/time, and each level's four slots — empty, building with
    /// progress, or complete. An occupied slot carries `output: {kind,
    /// amount}` at its real level.
    #[func]
    fn underground_snapshot(&self) -> VarDictionary {
        with_app(|app| underground_snapshot_dict(app.world())).unwrap_or_default()
    }

    /// Read-only reinforcement state for the Defense-tray button and its
    /// hover card, safe in every session phase and before any fixture
    /// exists: the bought step and the last one, the next step's price
    /// (empty after the last), and each repairable kind's health now and
    /// after the next step (no `next` after the last).
    #[func]
    fn reinforcement_snapshot(&self) -> VarDictionary {
        with_app(|app| reinforcement_snapshot_dict(app.world())).unwrap_or_default()
    }

    /// Explicit Start -> Playing. Gameplay commands and the fixed steps stay
    /// session-locked until this is called.
    #[func]
    fn start_match(&self) -> bool {
        let Some(mut app_node) = bevy_app_singleton() else {
            return false;
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return false;
        };
        start_match(app.world_mut());
        true
    }

    /// Pause/Resume. Changes the session phase only — never
    /// `Engine.time_scale`, which stays the headless sim-speed control.
    #[func]
    fn set_paused(&self, paused: bool) -> bool {
        let Some(mut app_node) = bevy_app_singleton() else {
            return false;
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return false;
        };
        set_paused(app.world_mut(), paused);
        true
    }

    /// Restart = the existing clear + reseed reset seam, returning the
    /// normal skirmish to Start.
    #[func]
    fn restart_match(&mut self) -> bool {
        self.reset_fixture()
    }

    #[func]
    fn reset_benchmark_fixture(&mut self) -> bool {
        let Some(mut app_node) = bevy_app_singleton() else {
            return false;
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return false;
        };

        reset_benchmark_world(app.world_mut());
        // Same stale-cache hazard as the fixture reset: the benchmark's fresh
        // map can reuse a revision the bridge already cached from the
        // previous match, and the cached payload would then outlive the
        // reset — drop it so the next fetch rebuilds from the reseeded map.
        self.visibility_cache = None;
        true
    }

    /// Sim-speed multiplier for headless gate runs. Scales Godot's
    /// `Engine.time_scale` (the 0.12 fixed-loop tick-rate authority) and
    /// `Time<Virtual>`; never touches `max_delta`.
    #[func]
    fn set_sim_speed(&self, relative_speed: f64) -> bool {
        if !relative_speed.is_finite() || relative_speed <= 0.0 {
            return false;
        }
        let Some(mut app_node) = bevy_app_singleton() else {
            return false;
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return false;
        };
        // godot-bevy 0.12's `godot_fixed_driver` takes its tick delta from
        // `_physics_process`, scaled by `Engine.time_scale`, and ignores
        // `Time<Virtual>`'s relative speed — so the engine-wide knob is the
        // tick-rate authority. The virtual-speed write stays to keep
        // Bevy-side render clocks consistent.
        Engine::singleton().set_time_scale(relative_speed);
        app.world_mut()
            .resource_mut::<Time<Virtual>>()
            .set_relative_speed_f64(relative_speed);
        true
    }

    /// Frame-scoped combat events for cosmetics: drains and returns every
    /// event staged since the previous drain while the session is Playing,
    /// plus the settle tick's events on Result — `strike()` records the
    /// killing blow and resolves the match in the same fixed tick, and those
    /// events must present once. Returns an empty array in Start/Paused. The
    /// guard is defense in depth: `step_combat` clears `CombatEvents` on
    /// every non-Result tick — Playing or frozen — and `stage_combat_events`
    /// drops the queue on frozen ticks, so stale events can never survive a
    /// pause to replay as fresh effects.
    #[func]
    fn drain_combat_events(&self) -> Array<VarDictionary> {
        let Some(mut app_node) = bevy_app_singleton() else {
            return Array::new();
        };
        let mut app_node = app_node.bind_mut();
        let Some(app) = app_node.get_app_mut() else {
            return Array::new();
        };
        take_presentable_events(app.world_mut())
            .into_iter()
            .map(combat_event_dict)
            .collect()
    }

    /// Monotonic count of strikes recorded in the world: the benchmark's
    /// liveness checkpoint diffs it between windows instead of calling
    /// `drain_combat_events`, whose buffer the battlefield controller
    /// already drains every rendered frame for cosmetics. 0 when no combat
    /// has run in the current world; reset paths drop it with the match.
    #[func]
    fn combat_event_total(&self) -> i64 {
        with_app(|app| {
            app.world()
                .get_resource::<CombatEventTotal>()
                .map(|total| total.0 as i64)
                .unwrap_or(0)
        })
        .unwrap_or(0)
    }

    /// Cells of destroyed completed Team-1 Gates as flat inclusive `[x, y, ...]`
    /// grid pairs in destruction order. Empty when no Gate is lost; placement
    /// on a cell and any match reset clear the sim's `LostGates` resource.
    #[func]
    fn lost_gate_cells(&self) -> PackedInt32Array {
        with_app(|app| PackedInt32Array::from_iter(lost_gate_cells_payload(app.world())))
            .unwrap_or_default()
    }

    /// Monotonic applied-tick counter for cheap per-frame polling: a
    /// dynamic snapshot's contents can only change inside the fixed tick,
    /// so a consumer that diffs this rebuilds at most once per tick
    /// instead of once per rendered frame.
    #[func]
    fn sim_tick(&self) -> i64 {
        with_app(|app| {
            app.world()
                .get_resource::<SimTick>()
                .map(|tick| tick.0 as i64)
                .unwrap_or_default()
        })
        .unwrap_or_default()
    }

    /// The authored fortress census `reset_benchmark_fixture` seeds — the
    /// Godot runner asserts its building views against this instead of a
    /// copied literal.
    #[func]
    fn benchmark_building_count(&self) -> i64 {
        benchmark_building_count() as i64
    }

    /// The survival fixture census `setup_fixture`/`reset_fixture` seed
    /// (bare base + starting wall ring) — smokes assert settled building
    /// views against this instead of a copied literal.
    #[func]
    fn survival_building_count(&self) -> i64 {
        survival_building_count() as i64
    }

    #[func]
    fn command_feedback_revision(&self) -> i64 {
        with_app(|app| {
            app.world()
                .get_resource::<CommandFeedback>()
                .map(|feedback| feedback.revision as i64)
                .unwrap_or_default()
        })
        .unwrap_or_default()
    }

    /// Monotonic Team-1 visibility revision for cheap per-frame polling: fog,
    /// ruins and the minimap fetch the packed snapshot only when the payload
    /// they actually draw changes. `-1` when no visibility state exists.
    #[func]
    fn visibility_revision(&self) -> i64 {
        with_app(|app| {
            app.world()
                .get_resource::<VisibilityMap>()
                .map(|visibility| visibility.team_revision(TeamId(1)) as i64)
                .unwrap_or(-1)
        })
        .unwrap_or(-1)
    }

    /// Any-team visibility revision. This is not a fog payload key: the
    /// benchmark uses it as the visibility-system liveness witness because
    /// alien scouting is real visibility churn even while the Team-1 bitmap
    /// is unchanged.
    #[func]
    fn visibility_any_revision(&self) -> i64 {
        with_app(|app| {
            app.world()
                .get_resource::<VisibilityMap>()
                .map(|visibility| visibility.revision() as i64)
                .unwrap_or(-1)
        })
        .unwrap_or(-1)
    }

    /// Packed Team-1 fog payload: map width/height, row-major cell states
    /// (0 Unexplored / 1 Explored / 2 Visible), and the revision observed
    /// during the read so a consumer can detect a mid-read change. Empty
    /// dict when visibility state is absent. Cached per revision: both
    /// GDScript consumers poll every frame and fetch only on change, so at
    /// most one rebuild lands per revision change.
    #[func]
    fn visibility_snapshot(&mut self) -> VarDictionary {
        with_app(|app| {
            let world = app.world();
            let Some(visibility) = world.get_resource::<VisibilityMap>() else {
                return VarDictionary::new();
            };
            let revision = visibility.team_revision(TeamId(1)) as i64;
            if let Some((cached_revision, cached)) = &self.visibility_cache
                && *cached_revision == revision
            {
                return cached.clone();
            }
            let Some(map) = world.get_resource::<GridMap>() else {
                return VarDictionary::new();
            };
            let states = visibility.packed_cell_states(TeamId(1), map.width(), map.height());
            let (fog_darkness, minimap_rgb) = visibility_presentation_payload(&states, map.width());
            let states = PackedInt32Array::from_iter(states.into_iter().map(i32::from));
            let fog_darkness = PackedByteArray::from(fog_darkness);
            let minimap_rgb = PackedByteArray::from(minimap_rgb);
            let mut dict = VarDictionary::new();
            dict.set("width", i64::from(map.width()));
            dict.set("height", i64::from(map.height()));
            dict.set("revision", revision);
            dict.set("states", &states);
            dict.set("fog_darkness", &fog_darkness);
            dict.set("minimap_rgb", &minimap_rgb);
            self.visibility_cache = Some((revision, dict.clone()));
            dict
        })
        .unwrap_or_default()
    }

    /// The authored obstacle rectangles: flat quads
    /// `[min_x, min_y, max_x, max_y, ...]` of grid cells with INCLUSIVE
    /// maximum bounds — the same `fixture::RUINS` table the simulation
    /// blocks through `GridMap::set_blocked_rect`. Static data, so the
    /// snapshot is safe to read before the first fixed tick; the
    /// presentation layer derives mesh centers and sizes from this payload
    /// and never keeps a second coordinate list.
    #[func]
    fn obstacle_rects(&self) -> PackedInt32Array {
        let mut rects = PackedInt32Array::new();
        for (min, max) in RUINS {
            rects.push(min.x);
            rects.push(min.y);
            rects.push(max.x);
            rects.push(max.y);
        }
        rects
    }

    /// Static authored map shape for the minimap/world canvas: `width`/
    /// `height` are the fixture constants the `GridMap`, fog packing and
    /// entry zones all derive from; `research_center_x`/`research_center_y`
    /// are the authored Research Center footprint's world-space center;
    /// `resource_count` is the `RESOURCES` table length the seeded
    /// `ResourceIndex` must equal. Reads fixture constants only — no world,
    /// no fixture clone, no fog — so it answers before the first seed and
    /// identically on every reset.
    #[func]
    fn map_layout_snapshot(&self) -> VarDictionary {
        map_layout_snapshot_dict()
    }

    #[func]
    fn command_feedback(&self) -> GString {
        GString::from(latest_feedback().to_string().as_str())
    }

    /// The same sentence as template + values, for `I18n.render`.
    #[func]
    fn command_feedback_message(&self) -> Array<VarDictionary> {
        latest_feedback().to_array()
    }

    /// Typed code of the latest rejection, `-1` when nothing was rejected.
    /// Discriminant order follows `RejectReason` declaration order.
    #[func]
    fn last_reject_code(&self) -> i32 {
        with_app(|app| {
            app.world()
                .get_resource::<CommandFeedback>()
                .and_then(|feedback| feedback.last_reject_code)
                .map(|reason| reason as i32)
                .unwrap_or(-1)
        })
        .unwrap_or(-1)
    }

    /// Team 1 economy state: stockpile, population, idle workers, the
    /// current gather rate, current surface heat, and the latest rejection
    /// code.
    /// `last_reject_code` follows `RejectReason` discriminant order (-1 =
    /// none); `gather_rate` is the team's current resources/second;
    /// `heat_supply`/`heat_demand`/`surface_efficiency` mirror the sim's
    /// heat totals with the one neutral-default efficiency accessor (an
    /// absent state reads 0/0 at full efficiency).
    #[func]
    fn economy_snapshot(&self) -> VarDictionary {
        with_app(|app| {
            let world = app.world();
            let mut dict = VarDictionary::new();
            let state = world
                .get_resource::<TeamEconomy>()
                .and_then(|economy| economy.0.get(&TeamId(1)));
            let stockpile = state.map(|state| state.stockpile).unwrap_or_default();
            dict.set("food", i64::from(stockpile.food));
            dict.set("scrap", i64::from(stockpile.scrap));
            dict.set("coal", i64::from(stockpile.coal));
            dict.set("crystals", i64::from(stockpile.crystals));
            dict.set(
                "population_used",
                i64::from(population_used(world, TeamId(1))),
            );
            dict.set(
                "population_cap",
                i64::from(population_cap(world, TeamId(1))),
            );
            dict.set("gather_rate", f64::from(BASE_GATHER_RATE));
            let (heat_supply, heat_demand, efficiency) = heat_fields(world);
            dict.set("heat_supply", i64::from(heat_supply));
            dict.set("heat_demand", i64::from(heat_demand));
            dict.set("surface_efficiency", f64::from(efficiency));
            let idle = idle_worker_ids(world, TeamId(1));
            dict.set("idle_workers", idle.len() as i64);
            dict.set(
                "idle_worker_ids",
                &PackedInt32Array::from_iter(idle.iter().filter_map(|id| i32::try_from(id.0).ok())),
            );
            dict.set(
                "last_reject_code",
                world
                    .get_resource::<CommandFeedback>()
                    .and_then(|feedback| feedback.last_reject_code)
                    .map(|reason| reason as i32)
                    .unwrap_or(-1),
            );
            dict
        })
        .unwrap_or_default()
    }

    /// One building's state by stable id: completion, construction and queue
    /// progress (0..1), the local player's live builder census (`builder_count`
    /// includes workers still walking to the site; `working_builder_count`
    /// counts only arrived workers, capped; both are zero for enemy buildings),
    /// the capped Rust-computed
    /// `construction_remaining_seconds` (0 complete, -1 when no worker is
    /// working or the phase is frozen), heat-scaled queue head remaining
    /// seconds (`queue_remaining`; -1 when the head cannot advance — blocked
    /// population/spawn or a non-Playing phase — so no countdown renders),
    /// queue head label, the full ordered `training_queue`, blocked code
    /// (0 = none), and rally cell (-1/-1 when unset). A producer with no
    /// queue reports an empty array. Empty dict
    /// when the building does not exist or is a hidden enemy — fog must not
    /// leak health/queue/construction through stale ids.
    #[func]
    fn building_snapshot(&self, building_id: i32) -> VarDictionary {
        with_app_mut(|app| {
            let world = app.world_mut();
            let mut dict = VarDictionary::new();
            let Ok(raw_id) = u32::try_from(building_id) else {
                return dict;
            };
            let Some(entity) = world
                .get_resource::<BuildingIndex>()
                .and_then(|index| index.entity(BuildingId(raw_id)))
            else {
                return dict;
            };
            if building_hidden_from_local_player(world, entity) {
                return dict;
            }
            let Some(building) = world.get::<Building>(entity) else {
                return dict;
            };
            let (id, team, kind, construction) = (
                building.id,
                building.team,
                building.kind,
                building.construction,
            );

            dict.set("id", i64::from(id.0));
            dict.set("kind", &debug_variant(kind));
            dict.set("team_id", i64::from(team.0));
            dict.set("complete", construction.complete);
            let (health_current, health_max) = building_health(world, entity);
            dict.set("health", i64::from(health_current));
            dict.set("max_health", i64::from(health_max));
            let spec = building_spec(kind);
            let progress = construction_progress(&construction, spec.build_seconds);
            dict.set("construction_progress", f64::from(progress));
            let (builder_count, working_builders) =
                snapshot_builder_counts(world, team, id, construction.complete);
            let working_builders = working_builders.min(MAX_BUILDERS_PER_SITE);
            dict.set("builder_count", builder_count as i64);
            dict.set("working_builder_count", working_builders as i64);
            dict.set(
                "construction_remaining_seconds",
                construction_remaining_seconds(
                    spec.build_seconds,
                    construction.progress_seconds,
                    working_builders,
                    construction.complete,
                    gameplay_active(world),
                ),
            );

            let queue = world.get::<ProductionQueue>(entity);
            // The full FIFO in arrival order; a seeded producer has no queue
            // component until the first accepted enqueue heals it.
            let mut training_queue: Array<GString> = Array::new();
            for job in queue.into_iter().flat_map(|queue| queue.jobs.iter()) {
                training_queue.push(&GString::from(queue_head_label(job).as_str()));
            }
            dict.set("training_queue", &training_queue);
            match queue.and_then(|queue| queue.jobs.front()) {
                Some(job) => {
                    dict.set(
                        "queue_label",
                        &GString::from(queue_head_label(job).as_str()),
                    );
                    let required = job_seconds(job);
                    let progress = queue.map_or(0.0, |queue| queue.progress_seconds);
                    dict.set(
                        "queue_progress",
                        f64::from(if required > 0.0 {
                            (progress / required).clamp(0.0, 1.0)
                        } else {
                            0.0
                        }),
                    );
                    // A stalled head reports no countdown: blocked jobs sit
                    // at 100% forever, and a frozen phase never advances.
                    let stalled =
                        queue.and_then(|queue| queue.blocked).is_some() || !gameplay_active(world);
                    dict.set(
                        "queue_remaining",
                        f64::from(if stalled {
                            -1.0
                        } else {
                            queue_head_remaining_seconds(
                                required,
                                progress,
                                surface_efficiency(world),
                            )
                        }),
                    );
                }
                None => {
                    // Seeded producers have no queue component until the first
                    // accepted enqueue heals it; report an empty queue.
                    dict.set("queue_label", &GString::from(""));
                    dict.set("queue_progress", 0.0_f64);
                    dict.set("queue_remaining", 0.0_f64);
                }
            }
            dict.set(
                "blocked_reason",
                queue
                    .and_then(|queue| queue.blocked)
                    .map(|reason| reason as i32)
                    .unwrap_or(0),
            );
            match world.get::<RallyPoint>(entity) {
                Some(rally) => {
                    dict.set("rally_x", i64::from(rally.0.x));
                    dict.set("rally_y", i64::from(rally.0.y));
                }
                None => {
                    dict.set("rally_x", -1_i64);
                    dict.set("rally_y", -1_i64);
                }
            }
            dict
        })
        .unwrap_or_default()
    }

    /// One unit's `WorkerTask` for command round-trip assertions: the task
    /// variant name plus the resource/building ids it names (-1 when the
    /// task names none), its live `Carry` as `carry_amount` +
    /// `carry_kind` (0 / "" when empty), its accepted `MoveOrder` goal
    /// cell as `move_goal_x`/`move_goal_y` (-1 when it has no order), and
    /// its authoritative `SimPosition.current` as `pos_x`/`pos_y` — the sim
    /// position, never the lagging interpolated view. Empty
    /// dict for a missing unit, a unit with no worker task, or a fog-hidden
    /// enemy — task/carry data must not leak through stale ids.
    #[func]
    fn unit_task_snapshot(&self, unit_id: i32) -> VarDictionary {
        with_app(|app| {
            let world = app.world();
            let mut dict = VarDictionary::new();
            let Ok(raw_id) = u32::try_from(unit_id) else {
                return dict;
            };
            let Some(entity) = world
                .get_resource::<UnitIndex>()
                .and_then(|index| index.entity(UnitId(raw_id)))
            else {
                return dict;
            };
            if unit_hidden_from_local_player(world, entity) {
                return dict;
            }
            let Some(task) = world.get::<WorkerTask>(entity) else {
                return dict;
            };
            let (name, source, building) = match task {
                WorkerTask::Idle => ("Idle", -1, -1),
                WorkerTask::ToSource { source, .. } => ("ToSource", i64::from(source.0), -1),
                WorkerTask::Gathering { source } => ("Gathering", i64::from(source.0), -1),
                WorkerTask::ToDropoff {
                    source, dropoff, ..
                } => ("ToDropoff", i64::from(source.0), i64::from(dropoff.0)),
                WorkerTask::ToConstruction { building, .. } => {
                    ("ToConstruction", -1, i64::from(building.0))
                }
                WorkerTask::Constructing { building, .. } => {
                    ("Constructing", -1, i64::from(building.0))
                }
            };
            dict.set("task", &GString::from(name));
            dict.set("source", source);
            dict.set("building", building);
            let (carry_amount, carry_kind) = match world.get::<Carry>(entity) {
                Some(Carry::Holding { kind, amount }) => (amount.get(), kind_name(*kind)),
                _ => (0, GString::from("")),
            };
            dict.set("carry_amount", i64::from(carry_amount));
            dict.set("carry_kind", &carry_kind);
            let goal = world.get::<MoveOrder>(entity).map(|order| order.goal);
            dict.set("move_goal_x", goal.map_or(-1, |cell| i64::from(cell.x)));
            dict.set("move_goal_y", goal.map_or(-1, |cell| i64::from(cell.y)));
            let position = world.get::<SimPosition>(entity);
            dict.set(
                "pos_x",
                position.map_or(0.0, |position| f64::from(position.current.x)),
            );
            dict.set(
                "pos_y",
                position.map_or(0.0, |position| f64::from(position.current.y)),
            );
            dict
        })
        .unwrap_or_default()
    }

    /// Authoritative position of a visible unit; hidden or missing units
    /// return an empty dictionary.
    #[func]
    fn unit_position_snapshot(&self, unit_id: i32) -> VarDictionary {
        with_app(|app| {
            let world = app.world();
            let mut dict = VarDictionary::new();
            let Ok(raw_id) = u32::try_from(unit_id) else {
                return dict;
            };
            let Some(entity) = world
                .get_resource::<UnitIndex>()
                .and_then(|index| index.entity(UnitId(raw_id)))
            else {
                return dict;
            };
            if unit_hidden_from_local_player(world, entity) {
                return dict;
            }
            if let Some(position) = world.get::<SimPosition>(entity) {
                dict.set("pos_x", f64::from(position.current.x));
                dict.set("pos_y", f64::from(position.current.y));
            }
            dict
        })
        .unwrap_or_default()
    }

    /// `{kind, team_id, health, max_health, damage}` of one unit the local
    /// player can see, empty otherwise. Read per unit: health is the live
    /// component, which crowded waves raise per spawn.
    #[func]
    fn unit_stats_snapshot(&self, unit_id: i32) -> VarDictionary {
        with_app(|app| {
            let mut dict = VarDictionary::new();
            let Some(stats) = unit_stats(app.world(), unit_id) else {
                return dict;
            };
            dict.set("kind", &kind_name(stats.kind));
            dict.set("team_id", i64::from(stats.team.0));
            dict.set("health", i64::from(stats.health));
            dict.set("max_health", i64::from(stats.max_health));
            dict.set("damage", i64::from(stats.damage));
            dict
        })
        .unwrap_or_default()
    }

    /// Read-only placement validation through the authoritative
    /// `validate_placement`; mutates nothing. Reports the spec footprint plus
    /// validity and reject code (-1 = valid).
    #[func]
    fn placement_preview(&self, kind: GString, anchor_x: i32, anchor_y: i32) -> VarDictionary {
        with_app(|app| {
            let mut dict = VarDictionary::new();
            let Some(kind) = parse_building_kind(&kind) else {
                return dict;
            };
            let world = app.world();
            let spec = building_spec(kind);
            dict.set("anchor_x", i64::from(anchor_x));
            dict.set("anchor_y", i64::from(anchor_y));
            dict.set("width", i64::from(spec.width));
            dict.set("height", i64::from(spec.height));

            let outcome = world
                .get_resource::<GridMap>()
                .ok_or(RejectReason::UnknownUnit)
                .and_then(|map| {
                    validate_placement(
                        world,
                        map,
                        TeamId(1),
                        kind,
                        GridPos::new(anchor_x, anchor_y),
                    )
                });
            match outcome {
                Ok(_) => {
                    dict.set("valid", true);
                    dict.set("reject_code", -1_i32);
                    dict.set("reject_text", &GString::from(""));
                    dict.set("reject_message", &Message::default().to_array());
                }
                Err(reason) => {
                    dict.set("valid", false);
                    dict.set("reject_code", reason as i32);
                    let message = format_placement_reject(
                        world,
                        kind,
                        GridPos::new(anchor_x, anchor_y),
                        reason,
                    );
                    dict.set("reject_text", &GString::from(message.to_string().as_str()));
                    dict.set("reject_message", &message.to_array());
                }
            }
            dict
        })
        .unwrap_or_default()
    }

    /// Catalogue action data computed from the Rust catalogue, so GDScript
    /// never hardcodes gameplay costs or unlocks. Keys:
    /// - "units": {kind -> {food, scrap, coal, crystals, seconds,
    ///   producer, max_health, damage?, range?, counter_target?,
    ///   counter_bonus?}} — train cost (all four currencies, always
    ///   present), train seconds, producing building kind name, max health,
    ///   and the optional combat stats (absent for noncombatants). Human
    ///   kinds only: this map is also the training catalogue.
    /// - "buildings": {kind -> {food, scrap, coal, crystals, seconds,
    ///   width, height, population, unlock_points, max_health,
    ///   heat_supply, heat_demand, damage?, range?, counter_target?,
    ///   counter_bonus?}} — build cost, build seconds, footprint,
    ///   population capacity contribution, the catalogue-derived research
    ///   point threshold (0 = always available), heat contribution and
    ///   optional combat stats.
    /// - "research": {target_points, base_per_second, analyze_cost,
    ///   analyze_gain_points, wave_growth_points} — the static research
    ///   tuning, including the `RESEARCH_WAVE_BOOST_PERCENT` milestone; the
    ///   live state rides the separate dynamic `research_snapshot`.
    /// - "underground": {slots, room_kinds, rooms} — the slot count per
    ///   level, the wire-name order for menus, and each room's `min_level`,
    ///   typed cost, build seconds, effect fields and `output: {kind,
    ///   amount}` (at `min_level`) straight off the catalogue table. The
    ///   live depth/dig/slot state rides the separate dynamic
    ///   `underground_snapshot`.
    /// - "carry_limit": the Rust `CARRY_LIMIT` a worker Carry can reach.
    /// - "max_builders_per_site": the catalogue builder cap the selection
    ///   panel renders beside the live builder count.
    #[func]
    fn catalogue_snapshot(&self) -> VarDictionary {
        catalogue_snapshot_dict()
    }
}

/// The one four-field cost serialization: every cost dict carries all four
/// currencies so GDScript never has to guess which fields exist.
fn cost_dict(cost: grus_sim::catalog::Cost) -> VarDictionary {
    let mut dict = VarDictionary::new();
    dict.set("food", i64::from(cost.food));
    dict.set("scrap", i64::from(cost.scrap));
    dict.set("coal", i64::from(cost.coal));
    dict.set("crystals", i64::from(cost.crystals));
    dict
}

/// One optional-combat serializer shared by the unit and building catalogue
/// rows: absent for noncombatants, so GDScript can test `has("damage")`
/// instead of guessing a zero-means-none convention.
fn set_combat_fields(entry: &mut VarDictionary, combat: Option<CombatSpec>) {
    let Some(combat) = combat else {
        return;
    };
    entry.set("damage", i64::from(combat.damage));
    entry.set("range", f64::from(combat.attack_range));
    entry.set("counter_target", &kind_name(combat.counter_target));
    entry.set("counter_bonus", i64::from(combat.counter_bonus));
}

/// Catalogue payload behind `catalogue_snapshot`, extracted so the bridge
/// method stays a thin `#[func]` wrapper. It builds Godot dictionaries, so
/// it can only run with the engine loaded — exercised through the GDScript
/// smokes, not unit tests.
fn catalogue_snapshot_dict() -> VarDictionary {
    let mut units = VarDictionary::new();
    for kind in UnitKind::HUMAN {
        let spec = unit_spec(kind);
        let mut entry = cost_dict(spec.cost);
        entry.set("seconds", i64::from(spec.train_seconds));
        entry.set("producer", &producer_kind_name(kind));
        entry.set("max_health", i64::from(spec.max_health));
        set_combat_fields(&mut entry, spec.combat);
        units.set(&kind_name(kind), &entry.to_variant());
    }
    let mut buildings = VarDictionary::new();
    for kind in BuildingKind::ALL {
        let spec = building_spec(kind);
        let mut entry = cost_dict(spec.cost);
        entry.set("seconds", i64::from(spec.build_seconds));
        entry.set("width", i64::from(spec.width));
        entry.set("height", i64::from(spec.height));
        entry.set("population", i64::from(spec.population_capacity));
        entry.set("max_health", i64::from(spec.max_health));
        entry.set("heat_supply", i64::from(spec.heat_supply));
        entry.set("heat_demand", i64::from(spec.heat_demand));
        if kind == BuildingKind::CoalFurnace {
            entry.set("coal_per_second", f64::from(FURNACE_COAL_PER_SECOND));
        }
        if is_dropoff(kind) {
            let mut accepted: Array<GString> = Array::new();
            for resource in ResourceKind::ALL {
                accepted.push(&kind_name(resource));
            }
            entry.set("dropoff_resources", &accepted.to_variant());
        }
        set_combat_fields(&mut entry, spec.combat);
        // The research-unlock threshold derives from the catalogue percent
        // through the sim's one `unlock_points` helper — no copied point
        // table lives in the bridge or GDScript.
        entry.set(
            "unlock_points",
            i64::from(unlock_points(spec.research_unlock_percent)),
        );
        buildings.set(&kind_name(kind), &entry.to_variant());
    }
    // Static research tuning, read once at UI init: the point target, the
    // four-currency Analyze price serialized by the one `cost_dict`, and
    // the per-Analyze point reward. Live points/rate/ETA stay out — those
    // ride the dynamic `research_snapshot`, so no milestone state or
    // cost/gain copy exists beside this static block.
    let mut research = VarDictionary::new();
    research.set("target_points", i64::from(RESEARCH_TARGET_POINTS));
    research.set("base_per_second", RESEARCH_BASE_PER_SECOND);
    research.set("analyze_cost", &cost_dict(ANALYZE_COST).to_variant());
    research.set("analyze_gain_points", ANALYZE_RESEARCH_GAIN);
    // The wave-growth milestone is the same percent helper the sim uses at
    // launch; two tower milestones ride their per-building rows above.
    research.set(
        "wave_growth_points",
        i64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)),
    );
    // Static underground tuning, read once at panel init: the slot count
    // per level, the wire-name order for menus, and each room's
    // min_level/cost/build-time/effect fields straight off the catalogue
    // table — the only room-rule/price source.
    let mut rooms = VarDictionary::new();
    let mut room_kinds: Array<GString> = Array::new();
    for kind in RoomKind::ALL {
        let spec = room_spec(kind);
        let mut entry = cost_dict(spec.cost);
        entry.set("min_level", i64::from(spec.min_level));
        entry.set("seconds", i64::from(spec.build_seconds));
        entry.set("population", i64::from(spec.population_capacity));
        match spec.output {
            Some((resource, rate)) => {
                entry.set("output_kind", &kind_name(resource));
                entry.set("output_rate", f64::from(rate));
            }
            None => {
                entry.set("output_kind", &GString::from(""));
                entry.set("output_rate", 0.0_f64);
            }
        }
        entry.set("research_per_second", spec.research_per_second);
        entry.set("heat_supply_base", i64::from(spec.heat_supply_base));
        entry.set(
            "heat_supply_per_level",
            i64::from(spec.heat_supply_per_level),
        );
        if let Some(output) = room_effect(&spec, spec.min_level) {
            entry.set("output", &room_output_dict(&output).to_variant());
        }
        rooms.set(&kind_name(kind), &entry.to_variant());
        room_kinds.push(&kind_name(kind));
    }
    let mut underground = VarDictionary::new();
    underground.set("slots", i64::from(ROOM_SLOTS_PER_LEVEL as u32));
    underground.set("rooms", &rooms.to_variant());
    underground.set("room_kinds", &room_kinds.to_variant());
    let mut catalogue = VarDictionary::new();
    catalogue.set("units", &units.to_variant());
    catalogue.set("buildings", &buildings.to_variant());
    catalogue.set("research", &research.to_variant());
    catalogue.set("underground", &underground.to_variant());
    catalogue.set("carry_limit", i64::from(CARRY_LIMIT));
    catalogue.set("max_builders_per_site", MAX_BUILDERS_PER_SITE as i64);
    catalogue
}

/// One byte per grid corner (width + 1 by height + 1), row-major, as
/// opacity: 255 unknown, 115 explored (mirrors `EXPLORED_ALPHA` in
/// `godot/scripts/fog_of_war.gd`: round(0.45 * 255) = 115) and 0 clear.
/// The corner dark values and minimap colors intentionally mirror the
/// GDScript visual contract; the smokes compare the shipped payload against
/// those constants.
const FOG_DARKNESS_EXPLORED: u8 = 115;
const FOG_DARKNESS_UNKNOWN: u8 = 255;
const MINIMAP_UNEXPLORED: GodotColor = GodotColor::from_rgb(0.05, 0.06, 0.09);
const MINIMAP_EXPLORED: GodotColor = GodotColor::from_rgb(0.17, 0.2, 0.27);
const MINIMAP_VISIBLE: GodotColor = GodotColor::from_rgb(0.5, 0.57, 0.64);

/// Builds the row-major fog corner-darkness bytes and the RGB8 minimap
/// pixels for one row-major packed Team-1 visibility payload. Each corner
/// takes the darkest of its up to four touching in-map cells, so a hidden
/// cell's own corners are never lighter than it while a clear cell next to
/// fog fades across that one cell. Keeping these loops in Rust avoids tens of
/// thousands of per-cell GDScript calls on every legitimate human-vision
/// redraw while preserving the exact binary layouts the scripts hand to Godot.
fn visibility_presentation_payload(states: &[u8], width: i32) -> (Vec<u8>, Vec<u8>) {
    if width <= 0 {
        return (Vec::new(), Vec::new());
    }
    let width = width as usize;
    let height = states.len() / width;
    let mut darkness = Vec::with_capacity((width + 1) * (height + 1));
    for corner_y in 0..=height {
        for corner_x in 0..=width {
            let mut darkest = 0;
            for dy in [-1isize, 0] {
                let y = corner_y as isize + dy;
                if !(0..height as isize).contains(&y) {
                    continue;
                }
                for dx in [-1isize, 0] {
                    let x = corner_x as isize + dx;
                    if !(0..width as isize).contains(&x) {
                        continue;
                    }
                    let state = states[y as usize * width + x as usize];
                    let opacity = match state {
                        0 => FOG_DARKNESS_UNKNOWN,
                        1 => FOG_DARKNESS_EXPLORED,
                        _ => 0,
                    };
                    darkest = darkest.max(opacity);
                }
            }
            darkness.push(darkest);
        }
    }
    let mut minimap_rgb = Vec::with_capacity(states.len() * 3);
    for state in states {
        let color = match state {
            0 => MINIMAP_UNEXPLORED,
            1 => MINIMAP_EXPLORED,
            _ => MINIMAP_VISIBLE,
        };
        minimap_rgb.extend_from_slice(&[color.r8(), color.g8(), color.b8()]);
    }

    (darkness, minimap_rgb)
}

/// One room slot of the dynamic underground read.
#[derive(Clone, Debug, Default, PartialEq)]
struct UndergroundSlotView {
    /// `None` in an empty slot.
    kind: Option<RoomKind>,
    complete: bool,
    /// 0..1 build progress (`1.0` when complete, `0.0` when empty).
    progress: f32,
    /// Build seconds left.
    remaining: f32,
    /// `room_effect` at this slot's level, also while building; `None` in an
    /// empty slot.
    output: Option<(String, f64)>,
}

/// One completed level of the dynamic underground read.
#[derive(Clone, Debug, PartialEq)]
struct UndergroundLevelView {
    /// 1-based level number.
    level: u32,
    /// Exactly `ROOM_SLOTS_PER_LEVEL` entries.
    slots: Vec<UndergroundSlotView>,
}

/// Engine-free dynamic read behind `underground_snapshot` (a `GString`
/// needs a live engine; this core does not): everything the panel needs in
/// one pass — depth, the dig's target/progress/remaining, the
/// Rust-computed next-level price/time and every level's slots — so
/// GDScript holds no mutable shadow model, dig-price math or room-effects
/// table.
#[derive(Clone, Debug, PartialEq)]
struct UndergroundView {
    depth: u32,
    excavating: bool,
    /// The dig that is running, or the one `excavate` would start next.
    target: u32,
    progress: f32,
    remaining: f32,
    /// Plain saturated price — a practically unaffordable depth reads as
    /// its saturated cost, never an "unavailable" state.
    next_cost: Cost,
    next_seconds: u32,
    levels: Vec<UndergroundLevelView>,
}

/// The one effect a room shows at `level`, as `(kind, amount)` in the
/// catalogue priority order — population, stockpile output (per second),
/// research (per second), then heat. The kind names the picture.
fn room_effect(spec: &RoomSpec, level: u32) -> Option<(String, f64)> {
    let (kind, amount) = if spec.population_capacity > 0 {
        ("Population".into(), f64::from(spec.population_capacity))
    } else if let Some((resource, rate)) = spec.output {
        // Catalogue rates are `f32`: widened as is, 0.4 reads 0.400000006.
        let rate = (f64::from(rate) * 1000.0).round() / 1000.0;
        (kind_name_str(resource), rate)
    } else if spec.research_per_second > 0.0 {
        ("Research".into(), spec.research_per_second)
    } else if spec.heat_supply_base > 0 || spec.heat_supply_per_level > 0 {
        ("Heat".into(), f64::from(spec.heat_supply_at(level)))
    } else {
        return None;
    };
    Some((kind, amount))
}

fn room_output_dict((kind, amount): &(String, f64)) -> VarDictionary {
    let mut dict = VarDictionary::new();
    dict.set("kind", &GString::from(kind.as_str()));
    dict.set("amount", *amount);
    dict
}

/// The read itself. `next_cost`/`next_seconds` always describe `target` —
/// the active dig's level while one runs (its duration is the same
/// catalogue row the progress fraction divides by), otherwise the next
/// level `excavate` would open.
fn underground_view(world: &World) -> UndergroundView {
    let underground = world.get_resource::<Underground>();
    let depth = underground.map_or(0, Underground::depth);
    let target = depth + 1;
    let (next_cost, next_seconds) = excavation_cost_and_seconds(target);
    let duration = next_seconds as f32;
    let (progress, remaining) = match underground.and_then(|state| state.excavation) {
        Some(dig) if duration > 0.0 => (
            (dig.elapsed_seconds / duration).clamp(0.0, 1.0),
            (duration - dig.elapsed_seconds).max(0.0),
        ),
        _ => (0.0, duration),
    };
    let excavating = underground.is_some_and(|state| state.excavation.is_some());

    let mut levels = Vec::new();
    if let Some(state) = underground {
        for (index, level) in state.levels.iter().enumerate() {
            let level_number = index as u32 + 1;
            let mut slots = Vec::with_capacity(ROOM_SLOTS_PER_LEVEL);
            for slot in &level.slots {
                let view = match slot {
                    None => UndergroundSlotView::default(),
                    Some(room) => {
                        let build = room_spec(room.kind).build_seconds as f32;
                        let complete = room.complete();
                        let (progress, remaining) = if complete || build <= 0.0 {
                            (1.0, 0.0)
                        } else {
                            (
                                (room.progress_seconds / build).clamp(0.0, 1.0),
                                (build - room.progress_seconds).max(0.0),
                            )
                        };
                        UndergroundSlotView {
                            kind: Some(room.kind),
                            complete,
                            progress,
                            remaining,
                            output: room_effect(&room_spec(room.kind), level_number),
                        }
                    }
                };
                slots.push(view);
            }
            levels.push(UndergroundLevelView {
                level: level_number,
                slots,
            });
        }
    }

    UndergroundView {
        depth,
        excavating,
        target,
        progress,
        remaining,
        next_cost,
        next_seconds,
        levels,
    }
}

/// Godot serialization of the view — one flat field per panel read, the
/// empty kind string marking an empty slot.
fn underground_snapshot_dict(world: &World) -> VarDictionary {
    let view = underground_view(world);
    let mut dict = VarDictionary::new();
    dict.set("depth", i64::from(view.depth));
    dict.set("excavating", view.excavating);
    dict.set("target", i64::from(view.target));
    dict.set("progress", f64::from(view.progress));
    dict.set("remaining", f64::from(view.remaining));
    dict.set("next_cost", &cost_dict(view.next_cost).to_variant());
    dict.set("next_seconds", i64::from(view.next_seconds));
    let mut levels: Array<VarDictionary> = Array::new();
    for level in &view.levels {
        let mut level_dict = VarDictionary::new();
        level_dict.set("level", i64::from(level.level));
        let mut slots: Array<VarDictionary> = Array::new();
        for slot in &level.slots {
            let mut slot_dict = VarDictionary::new();
            match slot.kind {
                Some(kind) => slot_dict.set("kind", &kind_name(kind)),
                None => slot_dict.set("kind", &GString::from("")),
            }
            slot_dict.set("complete", slot.complete);
            slot_dict.set("progress", f64::from(slot.progress));
            slot_dict.set("remaining", f64::from(slot.remaining));
            if let Some(output) = &slot.output {
                slot_dict.set("output", &room_output_dict(output).to_variant());
            }
            slots.push(&slot_dict);
        }
        level_dict.set("slots", &slots.to_variant());
        levels.push(&level_dict);
    }
    dict.set("levels", &levels.to_variant());
    dict
}

/// Everything the reinforcement button and its hover card need in one
/// pass — the bought step, the last one, the next step's price (`None`
/// after the last, serialized as an empty dict) and each repairable kind's
/// health now and after the next step (`None` after the last) — so
/// GDScript holds no step table or price math.
#[derive(Clone, Debug, PartialEq)]
struct ReinforcementView {
    level: u32,
    max_level: u32,
    /// The next step's price, or `None` once nothing is offered.
    cost: Option<Cost>,
    wall_now: u32,
    wall_next: Option<u32>,
    gate_now: u32,
    gate_next: Option<u32>,
}

/// The read itself. A world without `Reinforcement` reads step 0 through
/// the one neutral-default accessor; the health and price values come from
/// the catalogue derivations, never copied here.
fn reinforcement_view(world: &World) -> ReinforcementView {
    let level = reinforcement_step(world);
    let next = (level < REINFORCEMENT_MAX_STEP).then(|| level + 1);
    ReinforcementView {
        level,
        max_level: REINFORCEMENT_MAX_STEP,
        cost: next.map(reinforcement_cost),
        wall_now: health_at_step(BuildingKind::Wall, level),
        wall_next: next.map(|step| health_at_step(BuildingKind::Wall, step)),
        gate_now: health_at_step(BuildingKind::Gate, level),
        gate_next: next.map(|step| health_at_step(BuildingKind::Gate, step)),
    }
}

/// Godot serialization of the view — one flat field per button/hover-card
/// read, the building-kind wire names `catalogue_snapshot()` already uses,
/// `next` left out after the last step.
fn reinforcement_snapshot_dict(world: &World) -> VarDictionary {
    let view = reinforcement_view(world);
    let mut dict = VarDictionary::new();
    dict.set("level", i64::from(view.level));
    dict.set("max_level", i64::from(view.max_level));
    let cost = match view.cost {
        Some(cost) => cost_dict(cost),
        None => VarDictionary::new(),
    };
    dict.set("cost", &cost.to_variant());
    let mut health = VarDictionary::new();
    for (kind, now, next) in [
        (BuildingKind::Wall, view.wall_now, view.wall_next),
        (BuildingKind::Gate, view.gate_now, view.gate_next),
    ] {
        let mut entry = VarDictionary::new();
        entry.set("now", i64::from(now));
        if let Some(next) = next {
            entry.set("next", i64::from(next));
        }
        health.set(&kind_name(kind), &entry.to_variant());
    }
    dict.set("health", &health.to_variant());
    dict
}

#[bevy_app]
fn build_app(app: &mut App) {
    app.add_plugins(GodotAssetsPlugin)
        .add_plugins(GodotTransformSyncPlugin::default())
        .add_plugins(GodotPackedScenePlugin)
        .insert_resource(Time::<Fixed>::from_seconds(f64::from(SIM_STEP_SECONDS)))
        .init_resource::<SimTick>()
        .init_resource::<PendingCommands>()
        .init_resource::<PlacementCommandResults>()
        .init_resource::<CommandFeedback>()
        .init_resource::<LastRouteReject>()
        .init_resource::<StagedCombatEvents>()
        .add_systems(Startup, setup_fixture)
        .add_systems(
            Update,
            (
                attach_missing_gameplay_views,
                initialize_view_metadata,
                sync_view_visibility,
                sync_interpolated_unit_transforms,
                update_health_bars,
                update_building_view_states,
                update_worker_view_states,
            ),
        )
        .add_systems(
            FixedUpdate,
            (
                apply_pending_commands,
                advance_sim,
                drain_route_reject_feedback,
                stage_combat_events,
            )
                .chain(),
        );
    #[cfg(feature = "e2e")]
    app.add_plugins(bevy_e2e::BevyE2EPlugin);
    #[cfg(feature = "e2e")]
    app.add_plugins(e2e::GrusE2ePlugin);
}

fn decode_unit_ids(packed_ids: &PackedInt32Array) -> Vec<UnitId> {
    packed_ids
        .as_slice()
        .iter()
        .filter_map(|id| u32::try_from(*id).ok())
        .filter(|id| *id != 0)
        .map(UnitId)
        .collect()
}

fn parse_unit_kind(name: &GString) -> Option<UnitKind> {
    parse_unit_kind_str(name.to_string().as_str())
}

/// Engine-free `&str` core so unit tests can drive the parser (a `GString`
/// needs a live Godot engine, which unit tests do not have). The accepted
/// spellings come from the same `kind_name_str` the outbound serializers
/// use, so the wire name can never drift between directions.
fn parse_unit_kind_str(name: &str) -> Option<UnitKind> {
    UnitKind::HUMAN
        .into_iter()
        .find(|kind| kind_name_str(kind) == name)
}

/// Closed-string target kind beside the other parse helpers: only
/// `"unit"` / `"building"` map to a `CombatTarget`; anything else rejects at
/// the bridge.
fn parse_target_kind(kind: &GString, target_id: i32) -> Option<CombatTarget> {
    parse_target_kind_str(kind.to_string().as_str(), target_id)
}

fn parse_target_kind_str(kind: &str, target_id: i32) -> Option<CombatTarget> {
    let Ok(raw_id) = u32::try_from(target_id) else {
        return None;
    };
    // Stable ids are 1-based; 0 matches decode_unit_ids' reject convention.
    if raw_id == 0 {
        return None;
    }
    match kind {
        "unit" => Some(CombatTarget::Unit(UnitId(raw_id))),
        "building" => Some(CombatTarget::Building(BuildingId(raw_id))),
        _ => None,
    }
}

fn parse_building_kind(name: &GString) -> Option<BuildingKind> {
    parse_building_kind_str(name.to_string().as_str())
}

fn parse_build_room_command(level: i32, slot: i32, kind: &str) -> Option<PlayerCommand> {
    Some(PlayerCommand::BuildRoom {
        issuer: TeamId(1),
        level: u32::try_from(level).ok()?,
        slot: u8::try_from(slot).ok()?,
        kind: parse_room_kind_str(kind)?,
    })
}

/// Engine-free `&str` core of the room-kind parser — same wire-name
/// contract (`kind_name_str`) as the unit and building parsers, so the
/// accepted spellings can never drift between directions.
fn parse_room_kind_str(name: &str) -> Option<RoomKind> {
    RoomKind::ALL
        .into_iter()
        .find(|kind| kind_name_str(kind) == name)
}

fn parse_building_kind_str(name: &str) -> Option<BuildingKind> {
    // Every catalogue name parses — the seeded-only ResearchCenter included;
    // its placement rejection lives in the sim (`Locked`), not the parser.
    BuildingKind::ALL
        .into_iter()
        .find(|kind| kind_name_str(kind) == name)
}

/// The single engine-free kind wire name: outbound serializers
/// (`kind_name`, `debug_variant`) and both inbound `parse_*_kind_str`
/// cores share it, so the accepted spellings are defined exactly once.
fn kind_name_str(value: impl std::fmt::Debug) -> String {
    format!("{value:?}")
}

fn debug_variant(value: impl std::fmt::Debug) -> Variant {
    GString::from(kind_name_str(value).as_str()).to_variant()
}

fn kind_name(value: impl std::fmt::Debug) -> GString {
    GString::from(kind_name_str(value).as_str())
}

/// Player-facing words for a camel-case catalogue identifier:
/// `"ResearchCenter"` -> `"Research Center"`.
fn display_name(name: &str) -> String {
    let mut out = String::with_capacity(name.len() + 4);
    for (index, ch) in name.chars().enumerate() {
        if index > 0 && ch.is_ascii_uppercase() {
            out.push(' ');
        }
        out.push(ch);
    }
    out
}

/// The building kind that trains the given unit, per the fixed producer
/// compatibility table (Research Center trains Workers, Barracks Guards
/// and Riflemen).
fn producer_kind_name(kind: UnitKind) -> GString {
    for building in BuildingKind::ALL {
        if produces(building, ProductionKind::Unit(kind)) {
            return kind_name(building);
        }
    }
    GString::from("")
}

fn bevy_app_singleton() -> Option<Gd<BevyApp>> {
    Engine::singleton()
        .get_main_loop()?
        .try_cast::<SceneTree>()
        .ok()?
        .get_root()?
        .try_get_node_as::<BevyApp>("BevyAppSingleton")
}

/// Shared placement queueing for `place_building`/`place_building_request`:
/// parses the kind once and pushes the pending command, with the result
/// ticket attached only for the request-scoped variant.
fn queue_place_building(
    kind: &GString,
    anchor_x: i32,
    anchor_y: i32,
    request_id: Option<i64>,
) -> bool {
    let Some(kind) = parse_building_kind(kind) else {
        return false;
    };
    queue_command(
        PlayerCommand::PlaceBuilding {
            issuer: TeamId(1),
            kind,
            anchor: GridPos::new(anchor_x, anchor_y),
        },
        request_id,
    )
}

fn queue_command(command: PlayerCommand, placement_request_id: Option<i64>) -> bool {
    let Some(mut app_node) = bevy_app_singleton() else {
        return false;
    };
    let mut app_node = app_node.bind_mut();
    let Some(app) = app_node.get_app_mut() else {
        return false;
    };
    let Some(mut pending) = app.world_mut().get_resource_mut::<PendingCommands>() else {
        return false;
    };
    pending.0.push(PendingCommand {
        command,
        placement_request_id,
    });
    true
}

/// Drains the staged combat events while the session is Playing, and once
/// on Result: `strike()` pushes the killing blow and resolves the Town
/// Center destruction to Result in the same fixed tick, so that settle
/// tick's staged events must still drain or the winning hit/death cosmetics
/// never present. Start/Paused stay blocked — defense in depth on top of
/// `stage_combat_events` dropping the queue on frozen ticks, so nothing
/// frozen can ever replay as fresh cosmetics across a pause; Result keeps
/// the staged settle events until this drain reads them.
fn take_presentable_events(world: &mut World) -> Vec<CombatEvent> {
    if matches!(active_phase(world), MatchPhase::Start | MatchPhase::Paused) {
        return Vec::new();
    }
    let mut events = std::mem::take(
        &mut world
            .get_resource_or_insert_with(StagedCombatEvents::default)
            .0,
    );
    // Presentation permission is derived here, before dictionaries reach
    // GDScript: a hidden enemy attacker must not expose its stable id as a
    // tracer origin (GDScript never re-looks-up live attackers). The event's
    // position is the target's — always a friendly (always visible) when the
    // attacker is a hidden enemy — so hit/death feedback stays intact. Unit(0)
    // is the one absent identity, with no original kind to leak.
    for event in &mut events {
        if !attacker_presentable(world, event.attacker) {
            event.attacker = CombatTarget::Unit(UnitId(0));
        }
    }
    events
}

/// The attacker's stable identity may reach GDScript only when it exists and
/// is either friendly or currently visible to the local team. Missing or
/// fog-hidden units/buildings are scrubbed to the same absent identity.
/// Enemy attackers reuse the sim's one eligibility rule (foreign, live,
/// currently visible) instead of a parallel per-kind copy.
fn attacker_presentable(world: &World, attacker: CombatTarget) -> bool {
    resolve_target(world, attacker).is_some_and(|(_, team, health)| {
        health.current > 0 && (team == TeamId(1) || target_eligible(world, TeamId(1), attacker))
    })
}

/// A building is fog-hidden from the local player when it is an enemy whose
/// footprint is not currently Team-1 visible. Friendly buildings are always
/// presentable. Drives the `building_snapshot` empty dict and nothing else —
/// view rendering goes through `sync_view_visibility`.
fn building_hidden_from_local_player(world: &World, entity: Entity) -> bool {
    let Some(building) = world.get::<Building>(entity) else {
        return false;
    };
    if building.team == TeamId(1) {
        return false;
    }
    match world.get::<Footprint>(entity) {
        Some(footprint) => !visible_to(world, TeamId(1), *footprint),
        None => false,
    }
}

/// A unit is fog-hidden from the local player when it is an enemy whose
/// current cell is not Team-1 visible. Friendly units are always
/// presentable — the unit snapshot mirror of
/// `building_hidden_from_local_player`.
fn unit_hidden_from_local_player(world: &World, entity: Entity) -> bool {
    let Some(unit) = world.get::<Unit>(entity) else {
        return true;
    };
    if unit.team == TeamId(1) {
        return false;
    }
    let (Some(map), Some(position)) = (
        world.get_resource::<GridMap>(),
        world.get::<SimPosition>(entity),
    ) else {
        return true;
    };
    !visible_to(world, TeamId(1), map.world_to_cell(position.current))
}

/// Engine-free read behind `unit_stats_snapshot`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct UnitStats {
    kind: UnitKind,
    team: TeamId,
    health: u32,
    max_health: u32,
    /// Base damage, without the counter bonus; 0 for noncombatants.
    damage: u32,
}

/// `None` for a missing, dead or fog-hidden unit.
fn unit_stats(world: &World, unit_id: i32) -> Option<UnitStats> {
    let id = UnitId(u32::try_from(unit_id).ok()?);
    let entity = world.get_resource::<UnitIndex>()?.entity(id)?;
    if unit_hidden_from_local_player(world, entity) {
        return None;
    }
    let unit = world.get::<Unit>(entity)?;
    let health = world.get::<Health>(entity)?;
    (health.current > 0).then(|| UnitStats {
        kind: unit.kind,
        team: unit.team,
        health: health.current,
        max_health: health.max,
        damage: unit_spec(unit.kind)
            .combat
            .map_or(0, |combat| combat.damage),
    })
}

fn combat_event_dict(event: CombatEvent) -> VarDictionary {
    let mut dict = VarDictionary::new();
    let (attacker_kind, attacker_id) = combat_attacker_kind_and_id(event.attacker);
    dict.set("attacker_kind", &GString::from(attacker_kind));
    dict.set("attacker", i64::from(attacker_id));
    dict.set(
        "target_kind",
        &GString::from(match event.target {
            CombatTarget::Unit(_) => "unit",
            CombatTarget::Building(_) => "building",
        }),
    );
    dict.set(
        "target_id",
        i64::from(match event.target {
            CombatTarget::Unit(id) => id.0,
            CombatTarget::Building(id) => id.0,
        }),
    );
    dict.set("damage", i64::from(event.damage));
    dict.set("x", f64::from(event.position.x));
    dict.set("y", f64::from(event.position.y));
    dict.set("ranged", event.ranged);
    dict.set("killed", event.killed);
    dict
}

/// Builder census exposed through the local player's building snapshot. The
/// sim-wide census is raw truth for simulation; presentation must not expose
/// another team's worker movements through it.
fn snapshot_builder_counts(
    world: &mut World,
    team: TeamId,
    building: BuildingId,
    complete: bool,
) -> (usize, usize) {
    if team != TeamId(1) || complete {
        return (0, 0);
    }
    builder_counts(world, team, building)
}

/// Authoritative current/max health for the snapshot payload — the sim's
/// `Health` component, never the view's cached ratio (a delayed view sync
/// can make pre-existing damage look later than it is).
fn building_health(world: &World, entity: Entity) -> (u32, u32) {
    world
        .get::<Health>(entity)
        .map_or((0, 0), |health| (health.current, health.max))
}

fn combat_attacker_kind_and_id(attacker: CombatTarget) -> (&'static str, u32) {
    match attacker {
        CombatTarget::Unit(id) => ("unit", id.0),
        CombatTarget::Building(id) => ("building", id.0),
    }
}

fn with_app<T>(read: impl FnOnce(&App) -> T) -> Option<T> {
    let app_node = bevy_app_singleton()?;
    let app_node = app_node.bind();
    app_node.get_app().map(read)
}

fn with_app_mut<T>(write: impl FnOnce(&mut App) -> T) -> Option<T> {
    let mut app_node = bevy_app_singleton()?;
    app_node.bind_mut().get_app_mut().map(write)
}

fn setup_fixture(world: &mut World) {
    // A bridge reset (e.g. the benchmark fixture) can run before the first
    // fixed tick; its fresh world must not be double-seeded.
    if world.get_resource::<UnitIndex>().is_some() {
        return;
    }
    seed_survival_world(world);
    // Normal Godot setup boots into Start; start_match opens gameplay.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Start,
    });
}

/// The normal survival seed: the walled city seed with its interior (the
/// ring included) marked Explored without granting extra current vision.
fn seed_survival_world(world: &mut World) {
    seed_match_world(world, seed_survival);
    world.resource_scope(|world, map: Mut<GridMap>| {
        explore_area(world, &map, TeamId(1), starting_city_area());
    });
}

/// The one shared match seed path for boot, restart and the benchmark:
/// seeds with the caller's seed function (normal setup/reset use
/// `seed_survival` — bare base plus the completed starting wall ring;
/// the benchmark keeps the bare `seed_skirmish` base and extends it),
/// inserts the map, and inserts fresh Team-1 fog with an initial
/// refresh. Deliberately does NOT insert a `MatchSession` — normal
/// callers add `Start`; the benchmark stays session-free so the missing
/// session (Playing forever) can never freeze the load.
fn seed_match_world(world: &mut World, seed: fn(&mut World, &mut GridMap, &MapFixture)) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    seed(world, &mut map, &fixture);
    world.insert_resource(map);
    insert_fresh_visibility(world);
}

/// Normal runtime gameplay runs fogged: a fresh `VisibilityMap` beside the
/// session plus one initial refresh so the Start screen already has correct
/// fog. Every seed path calls this through `seed_match_world`.
fn insert_fresh_visibility(world: &mut World) {
    world.insert_resource(VisibilityMap::default());
    world.resource_scope(|world, map: Mut<GridMap>| refresh_visibility(world, &map));
}

#[allow(clippy::type_complexity)]
fn attach_missing_gameplay_views(
    mut commands: Commands,
    units: Query<(Entity, &SimPosition), (With<Unit>, Without<GameplayViewRequested>)>,
    buildings: Query<(Entity, &Footprint), (With<Building>, Without<GameplayViewRequested>)>,
    standalone_resources: Query<
        (Entity, &Footprint),
        (With<ResourceSource>, Without<GameplayViewRequested>),
    >,
    map: Res<GridMap>,
) {
    for (entity, position) in &units {
        attach_unit_view(
            &mut commands,
            entity,
            Transform::from_xyz(position.current.x, 0.0, position.current.y),
        );
    }
    for (entity, footprint) in &buildings {
        attach_view(
            &mut commands,
            entity,
            building_view_transform(footprint),
            "res://scenes/building_view.tscn",
        );
    }
    for (entity, footprint) in &standalone_resources {
        let center = map.cell_center(footprint.anchor);
        attach_view(
            &mut commands,
            entity,
            Transform::from_xyz(center.x, 0.0, center.y),
            "res://scenes/resource_view.tscn",
        );
    }
}

/// Scale the building view to its footprint so its normalized model fits the
/// blocked cells and placement preview.
/// `Footprint::anchor` is the top-left cell, so the transform centers on
/// anchor + half the footprint in each axis.
fn building_view_transform(footprint: &Footprint) -> Transform {
    Transform::from_xyz(
        footprint.anchor.x as f32 + f32::from(footprint.width) / 2.0,
        0.0,
        footprint.anchor.y as f32 + f32::from(footprint.height) / 2.0,
    )
    .with_scale(Vec3::new(
        f32::from(footprint.width),
        1.0,
        f32::from(footprint.height),
    ))
}

fn attach_view(commands: &mut Commands, entity: Entity, transform: Transform, path: &str) {
    commands.entity(entity).insert((
        transform,
        TransformSyncMetadata::default(),
        Node3DMarker,
        GodotScene::from_path(path),
        GameplayViewRequested,
    ));
}

/// Unit views opt out of godot-bevy's stock transform sync (no
/// `TransformSyncMetadata`/`Node3DMarker`): under 0.12 the stock path copies
/// Bevy→Godot only once per physics tick in FixedLast, which would fight the
/// per-render-frame interpolated writes in `sync_interpolated_unit_transforms`.
/// Grus is the single writer for unit view transforms. `Transform` stays —
/// `GodotScene` instantiation reads it for initial placement. Buildings and
/// resources are static and keep the stock sync path via `attach_view`.
fn attach_unit_view(commands: &mut Commands, entity: Entity, transform: Transform) {
    commands.entity(entity).insert((
        transform,
        GodotScene::from_path("res://scenes/unit_view.tscn"),
        GameplayViewRequested,
    ));
}

/// Exclusive (main-thread) because the authoritative-visibility predicates
/// read the `World` while the pass writes Godot node state — a parametric
/// `&World` would conflict with `GodotAccess`'s main-thread guard. Stamps
/// identity metadata AND the initial authoritative visibility in the same
/// pass, so a newly instantiated view never spends a frame visible before
/// the sim truth lands (scene roots default hidden).
fn initialize_view_metadata(world: &mut World) {
    #[allow(clippy::type_complexity)]
    let mut units = world.query_filtered::<
        (Entity, &Unit, &SimPosition, &GodotNodeHandle),
        Without<ViewMetaInitialized>,
    >();
    let unit_batch: Vec<(Entity, UnitId, TeamId, UnitKind, Vec2, GodotNodeHandle)> = units
        .iter(world)
        .map(|(entity, unit, position, handle)| {
            (
                entity,
                unit.id,
                unit.team,
                unit.kind,
                position.current,
                *handle,
            )
        })
        .collect();
    let mut buildings = world.query_filtered::<(
        Entity,
        &Building,
        &Footprint,
        &GodotNodeHandle,
    ), Without<ViewMetaInitialized>>();
    let building_batch: Vec<(
        Entity,
        BuildingId,
        BuildingKind,
        TeamId,
        Footprint,
        GodotNodeHandle,
    )> = buildings
        .iter(world)
        .map(|(entity, building, footprint, handle)| {
            (
                entity,
                building.id,
                building.kind,
                building.team,
                *footprint,
                *handle,
            )
        })
        .collect();
    let mut resources = world.query_filtered::<(
        Entity,
        &ResourceSource,
        &Footprint,
        &GodotNodeHandle,
    ), Without<ViewMetaInitialized>>();
    let resource_batch: Vec<(Entity, ResourceId, ResourceKind, Footprint, GodotNodeHandle)> =
        resources
            .iter(world)
            .map(|(entity, source, footprint, handle)| {
                (entity, source.id, source.kind, *footprint, *handle)
            })
            .collect();

    for (entity, id, team, kind, position, handle) in unit_batch {
        let Some(mut node) = node_from_handle(handle) else {
            continue;
        };
        node.set_meta("unit_id", &i64::from(id.0).to_variant());
        node.set_meta("team_id", &i64::from(team.0).to_variant());
        node.set_meta("unit_kind", &debug_variant(kind));
        // Borrow, never clone: `world_to_cell` is pure coordinate math, and
        // the exclusive pass needs the map only while no &mut is held.
        let cell = world.resource::<GridMap>().world_to_cell(position);
        let visible = team == TeamId(1) || visible_to(world, TeamId(1), cell);
        node.set_visible(visible);
        world.entity_mut(entity).insert(ViewMetaInitialized);
    }
    for (entity, id, kind, team, footprint, handle) in building_batch {
        let Some(mut node) = node_from_handle(handle) else {
            continue;
        };
        node.set_meta("building_id", &i64::from(id.0).to_variant());
        node.set_meta("building_kind", &debug_variant(kind));
        node.set_meta("team_id", &i64::from(team.0).to_variant());
        let visible = team == TeamId(1) || visible_to(world, TeamId(1), footprint);
        node.set_visible(visible);
        world.entity_mut(entity).insert(ViewMetaInitialized);
    }
    for (entity, id, kind, footprint, handle) in resource_batch {
        let Some(mut node) = node_from_handle(handle) else {
            continue;
        };
        node.set_meta("resource_id", &i64::from(id.0).to_variant());
        node.set_meta("resource_kind", &debug_variant(kind));
        // Standalone sources appear on first exploration and persist.
        let visible = explored_by(world, TeamId(1), footprint);
        node.set_visible(visible);
        world.entity_mut(entity).insert(ViewMetaInitialized);
    }
}

/// The exclusive pass can't hold a query borrow while mutating entities, so
/// it batches first; this helper only unwraps node handles.
fn node_from_handle(handle: GodotNodeHandle) -> Option<Gd<Node3D>> {
    Gd::<Node3D>::try_from_instance_id(handle.instance_id()).ok()
}

/// Maintains every gameplay view's `Node3D.visible` from the authoritative
/// Team-1 visibility each Update: friendly units/buildings always visible,
/// enemies only while currently visible, standalone resources once
/// explored and staying.
/// Exclusive for the same reason as `initialize_view_metadata`; the initial
/// stamp happens there, this system only maintains the value.
fn sync_view_visibility(world: &mut World) {
    let mut units = world.query::<(&Unit, &SimPosition, &GodotNodeHandle)>();
    let unit_batch: Vec<(TeamId, Vec2, GodotNodeHandle)> = units
        .iter(world)
        .map(|(unit, position, handle)| (unit.team, position.current, *handle))
        .collect();
    let mut buildings = world.query::<(&Building, &Footprint, &GodotNodeHandle)>();
    let building_batch: Vec<(TeamId, Footprint, GodotNodeHandle)> = buildings
        .iter(world)
        .map(|(building, footprint, handle)| (building.team, *footprint, *handle))
        .collect();
    let mut resources =
        world.query_filtered::<(&Footprint, &GodotNodeHandle), With<ResourceSource>>();
    let resource_batch: Vec<(Footprint, GodotNodeHandle)> = resources
        .iter(world)
        .map(|(footprint, handle)| (*footprint, *handle))
        .collect();

    for (team, position, handle) in unit_batch {
        // Borrow, never clone: `world_to_cell` is pure coordinate math.
        let cell = world.resource::<GridMap>().world_to_cell(position);
        set_view_visible(
            handle,
            team == TeamId(1) || visible_to(world, TeamId(1), cell),
        );
    }
    for (team, footprint, handle) in building_batch {
        set_view_visible(
            handle,
            team == TeamId(1) || visible_to(world, TeamId(1), footprint),
        );
    }
    for (footprint, handle) in resource_batch {
        set_view_visible(handle, explored_by(world, TeamId(1), footprint));
    }
}

/// Value-gated write: idle views don't re-raise Godot visibility flags.
fn set_view_visible(handle: GodotNodeHandle, visible: bool) {
    let Some(mut node) = node_from_handle(handle) else {
        return;
    };
    if node.is_visible() != visible {
        node.set_visible(visible);
    }
}

/// Health bars ride the existing per-entity Godot node handles: every
/// `Changed<Health>` tick forwards the ratio to the view script, which owns
/// the bar's primitive geometry. No per-frame GDScript world polling.
fn update_health_bars(
    changed: Query<(&Health, &GodotNodeHandle), Changed<Health>>,
    mut godot: GodotAccess,
) {
    for (health, handle) in &changed {
        let Some(mut node) = godot.try_get::<Node3D>(*handle) else {
            continue;
        };
        let ratio = if health.max == 0 {
            1.0
        } else {
            health.current as f32 / health.max as f32
        };
        node.call("set_health_ratio", &[ratio.to_variant()]);
    }
}

/// Engine-free triple behind `research_snapshot`: Team 1's monotonic
/// banked points, the same heat-scaled `research_rate` the advancement
/// step consumes, and the live ETA in simulated seconds. The read is
/// session-phase-free — a frozen match still reports its banked total and
/// would-be rate — and a missing `ResearchState` reads as zero points at
/// the catalogue base rate, the sim's own neutral default.
fn research_fields(world: &World) -> (f64, f64, f64) {
    let points = research_points(world);
    let rate = research_rate(world);
    let remaining = (f64::from(RESEARCH_TARGET_POINTS) - points).max(0.0);
    (points, rate, research_eta(remaining, rate))
}

/// The one ETA rule shared by the snapshot and its tests: completed
/// progress is checked before the rate — `0` exactly at the target —
/// then `remaining / rate`. The live rate can never be non-positive:
/// `surface_efficiency` is floored at the catalogue 25% minimum, so
/// `research_rate` never drops below 0.5 points/s and no unavailable
/// sentinel exists.
fn research_eta(remaining: f64, rate: f64) -> f64 {
    if remaining <= 0.0 {
        0.0
    } else {
        remaining / rate
    }
}

/// Engine-free heat triple behind `economy_snapshot`'s heat fields: the
/// live supply/demand totals and the exact fractional efficiency. A world
/// without `HeatState` reports 0/0 at full efficiency — the sim's own
/// neutral default, never a fake deficit.
fn heat_fields(world: &World) -> (u32, u32, f32) {
    let heat = world
        .get_resource::<HeatState>()
        .copied()
        .unwrap_or_default();
    (heat.supply, heat.demand, surface_efficiency(world))
}

/// The static authored map shape behind `map_layout_snapshot`, as plain
/// data so the shape/live-agreement contract is unit-testable
/// engine-free: the `MAP_WIDTH`/`MAP_HEIGHT` constants every `GridMap`,
/// fog pack and entry zone derives from, the authored Research Center
/// footprint's world-space center (the map midpoint), and the `RESOURCES`
/// census the seeded index must equal. Reads fixture constants and the
/// `TeamStart`/catalogue tables only — never a `World` or a cloned
/// `MapFixture` — so it is valid before the first seed.
struct MapLayout {
    width: i32,
    height: i32,
    research_center_x: f64,
    research_center_y: f64,
    resource_count: usize,
}

fn map_layout_fields() -> MapLayout {
    let spec = building_spec(BuildingKind::ResearchCenter);
    let anchor = MapFixture::team_starts()[0].research_center_anchor;
    let center = Footprint::new(anchor, spec.width, spec.height).center();
    MapLayout {
        width: MAP_WIDTH,
        height: MAP_HEIGHT,
        research_center_x: f64::from(center.x),
        research_center_y: f64::from(center.y),
        resource_count: RESOURCES.len(),
    }
}

/// One `map_layout_snapshot` payload entry as engine-free typed data:
/// the ruled key plus its value and Variant type — `Int` serializes as a
/// Godot `int`, `Float` as a `float` — so the boundary test can enumerate
/// the exact payload contract without a running engine.
#[derive(Clone, Copy, Debug, PartialEq)]
enum LayoutScalar {
    Int(i64),
    Float(f64),
}

#[cfg(test)]
impl LayoutScalar {
    fn int(self) -> i64 {
        match self {
            Self::Int(value) => value,
            Self::Float(_) => panic!("layout scalar is not an int"),
        }
    }

    fn float(self) -> f64 {
        match self {
            Self::Int(_) => panic!("layout scalar is not a float"),
            Self::Float(value) => value,
        }
    }
}

/// The `map_layout_snapshot` payload as plain typed entries — exactly the
/// five ruled keys with their Variant types and values — the single
/// source `map_layout_snapshot_dict` serializes into the dictionary, so
/// the boundary test verifies the same list the `#[func]` returns.
fn map_layout_snapshot_entries() -> [(&'static str, LayoutScalar); 5] {
    let layout = map_layout_fields();
    [
        ("width", LayoutScalar::Int(i64::from(layout.width))),
        ("height", LayoutScalar::Int(i64::from(layout.height))),
        (
            "research_center_x",
            LayoutScalar::Float(layout.research_center_x),
        ),
        (
            "research_center_y",
            LayoutScalar::Float(layout.research_center_y),
        ),
        (
            "resource_count",
            LayoutScalar::Int(i64::try_from(layout.resource_count).unwrap_or(i64::MAX)),
        ),
    ]
}

/// The exact `map_layout_snapshot` payload — the five ruled keys as
/// `Variant` entries — serialized in one place so the `#[func]` wrapper
/// and its boundary test share the same entries.
fn map_layout_snapshot_dict() -> VarDictionary {
    let mut dict = VarDictionary::new();
    for (key, value) in map_layout_snapshot_entries() {
        match value {
            LayoutScalar::Int(value) => dict.set(key, value),
            LayoutScalar::Float(value) => dict.set(key, value),
        }
    }
    dict
}

/// The catalogue-derived cold condition for one building view: Team 1,
/// construction complete, nonzero catalogue heat demand, and the live
/// surface efficiency below 1. Zero-demand kinds (Wall, Gate, Furnace)
/// can never read cold by construction.
fn building_is_cold(world: &World, team: TeamId, kind: BuildingKind, complete: bool) -> bool {
    team == TeamId(1)
        && complete
        && building_spec(kind).heat_demand > 0
        && surface_efficiency(world) < 1.0
}

/// The shared construction ratio behind the HUD snapshot and quantized view
/// pushes: complete is 1.0, a zero build time is 0%, otherwise elapsed /
/// build seconds clamped to 0..1.
fn construction_progress(construction: &ConstructionState, build_seconds: u32) -> f32 {
    if construction.complete {
        1.0
    } else if build_seconds == 0 {
        0.0
    } else {
        (construction.progress_seconds / build_seconds as f32).clamp(0.0, 1.0)
    }
}

/// Projects each building view's presentation state beside `update_health_bars`, never per-building
/// GDScript snapshot polling. `complete` lets the view swap the generic
/// construction site for its final kind model; `cold` lets it restyle;
/// `progress_step` is the quantized 5% construction ratio; `building` is
/// the HUD's working-builder truth for in-world construction feedback.
/// Transitions are value-gated here: steady-state views skip the dynamic
/// `set_state` call entirely.
fn update_building_view_states(world: &mut World) {
    let mut query = world.query_filtered::<
        (
            Entity,
            &GodotNodeHandle,
            Option<&BuildingLastViewState>,
        ),
        With<Building>,
    >();
    let batch: Vec<(Entity, GodotNodeHandle, Option<BuildingLastViewState>)> = query
        .iter(world)
        .map(|(entity, handle, last_state)| (entity, *handle, last_state.copied()))
        .collect();
    for (entity, handle, last_state) in batch {
        let Some(state) = building_view_state(world, entity) else {
            continue;
        };
        if last_state == Some(state) {
            continue;
        }
        let progress = f32::from(state.progress_step) / f32::from(CONSTRUCTION_PROGRESS_STEPS);
        if set_view_state(handle, state.complete, state.cold, progress, state.building) {
            world.entity_mut(entity).insert(state);
        }
    }
}

/// Dispatch the state when the Godot node exists; the caller handles value gating.
fn set_view_state(
    handle: GodotNodeHandle,
    complete: bool,
    cold: bool,
    progress: f32,
    actively_building: bool,
) -> bool {
    let Some(mut node) = node_from_handle(handle) else {
        return false;
    };
    node.call(
        "set_state",
        &[
            complete.to_variant(),
            cold.to_variant(),
            progress.to_variant(),
            actively_building.to_variant(),
        ],
    );
    true
}

/// Pure view-state derivation for one building entity, shared by the
/// value-gated `update_building_view_states` dispatch and unit tests.
fn building_view_state(world: &mut World, entity: Entity) -> Option<BuildingLastViewState> {
    let building = world.get::<Building>(entity)?;
    let (id, team, kind, construction) = (
        building.id,
        building.team,
        building.kind,
        building.construction,
    );
    let complete = construction.complete;
    let ratio = construction_progress(&construction, building_spec(kind).build_seconds);
    let progress_step = if complete {
        CONSTRUCTION_PROGRESS_STEPS
    } else {
        ((ratio * f32::from(CONSTRUCTION_PROGRESS_STEPS)) as u8)
            .min(CONSTRUCTION_PROGRESS_STEPS - 1)
    };
    let building =
        gameplay_active(world) && snapshot_builder_counts(world, team, id, complete).1 > 0;
    Some(BuildingLastViewState {
        complete,
        cold: building_is_cold(world, team, kind, complete),
        progress_step,
        building,
    })
}

/// The world x a Worker faces while it works: the footprint center of the
/// source it gathers or the site it constructs. `None` for every other task
/// (walking, carrying, idle), for a target that no longer exists, and while
/// the session is frozen (Start/Paused/Result), when no work progresses: the
/// task survives, so Resume pushes the same target again.
fn worker_view_state(world: &World, task: &WorkerTask) -> WorkerLastViewState {
    if !gameplay_active(world) {
        return WorkerLastViewState { target_x: None };
    }
    let target = match *task {
        WorkerTask::Gathering { source } => world
            .get_resource::<ResourceIndex>()
            .and_then(|index| index.entity(source)),
        WorkerTask::Constructing { building, .. } => world
            .get_resource::<BuildingIndex>()
            .and_then(|index| index.entity(building)),
        _ => None,
    };
    WorkerLastViewState {
        target_x: target
            .and_then(|entity| world.get::<Footprint>(entity))
            .map(|footprint| footprint.center().x),
    }
}

/// Projects each Worker's task onto its view as `set_working(working,
/// target_x)` so the painted Worker swings its action pose while gathering
/// or constructing. Value-gated like `update_building_view_states`: steady
/// workers skip the dynamic call entirely.
fn update_worker_view_states(world: &mut World) {
    let mut query = world.query::<(
        Entity,
        &WorkerTask,
        &GodotNodeHandle,
        Option<&WorkerLastViewState>,
    )>();
    let batch: Vec<(Entity, WorkerLastViewState, GodotNodeHandle)> = query
        .iter(world)
        .filter_map(|(entity, task, handle, last_state)| {
            let state = worker_view_state(world, task);
            (last_state != Some(&state)).then_some((entity, state, *handle))
        })
        .collect();
    for (entity, state, handle) in batch {
        let Some(mut node) = node_from_handle(handle) else {
            continue;
        };
        node.call(
            "set_working",
            &[
                state.target_x.is_some().to_variant(),
                state.target_x.unwrap_or(0.0).to_variant(),
            ],
        );
        world.entity_mut(entity).insert(state);
    }
}

fn reset_fixture_world(world: &mut World) {
    clear_gameplay_world(world);
    seed_survival_world(world);
    // A normal-skirmish restart returns the session to Start — fogged with a
    // fresh exploration state, same as a first boot.
    world.insert_resource(MatchSession {
        phase: MatchPhase::Start,
    });
    // The clear despawns the selector-bearing gameplay entities; reattach the
    // e2e selector surface to the reseeded fixture. Inert without BEVY_E2E=1.
    #[cfg(feature = "e2e")]
    e2e::attach_selectors(world);
}

fn reset_benchmark_world(world: &mut World) {
    clear_gameplay_world(world);
    // The benchmark always measures the authored load fixture through the
    // one ordinary start seed path — the bare base only, never the
    // survival starting ring.
    seed_match_world(world, seed_skirmish);
    // The benchmark extends the normal seed with the pure mixed workload —
    // roster, staging and initial orders belong to grus-sim — and inserts
    // no session: the missing session reads as Playing forever, which is
    // what keeps the load test from freezing on a settled match.
    world.resource_scope(|world, mut map: Mut<GridMap>| {
        extend_with_benchmark_workload(world, &mut map);
    });
}

/// One reset path shared by restart, fixture reset and the benchmark: the
/// sim-owned clear lives in grus-sim (`clear_match_world`, the seed's
/// inverse), so sim tests exercise the identical reset the bridge runs —
/// never a copied list that can drift. What remains here is only what the
/// bridge itself owns: staged combat events, queued commands and their
/// placement tickets, command feedback and the route-reject channel.
fn clear_gameplay_world(world: &mut World) {
    clear_match_world(world);
    // The staged combat-event buffer is bridge-owned, so the sim's shared
    // clear can't see it: leftover per-frame strikes die with the match here.
    world.remove_resource::<StagedCombatEvents>();
    if let Some(mut pending) = world.get_resource_mut::<PendingCommands>() {
        pending.0.clear();
    }
    if let Some(mut results) = world.get_resource_mut::<PlacementCommandResults>() {
        results.0.clear();
    }
    if let Some(mut feedback) = world.get_resource_mut::<CommandFeedback>() {
        feedback.revision = feedback.revision.wrapping_add(1);
        feedback.message = Phrase::new("Ready").into();
        feedback.last_reject_code = None;
    }
    if let Some(mut route_reject) = world.get_resource_mut::<LastRouteReject>() {
        route_reject.0.clear();
    }
}

fn apply_pending_commands(world: &mut World) {
    let commands = {
        let mut pending = world.resource_mut::<PendingCommands>();
        std::mem::take(&mut pending.0)
    };

    if commands.is_empty() {
        return;
    }

    let mut latest_feedback: Option<(Message, Option<RejectReason>)> = None;
    world.resource_scope(|world, mut map: Mut<GridMap>| {
        for pending in commands {
            let placement = match &pending.command {
                PlayerCommand::PlaceBuilding { kind, anchor, .. } => Some((*kind, *anchor)),
                _ => None,
            };
            // The order kind is noted before the sim consumes the command.
            let is_gather = matches!(pending.command, PlayerCommand::Gather { .. });
            let result = apply_player_command(world, &mut map, pending.command);
            // "The deposit is full": a Gather order in which every worker
            // refused as Crowded is empty-handed — a carrying worker's
            // Crowded means the drop-off is full instead. A refused worker
            // keeps what it carries, so the carry state is read afterwards.
            let deposit_full = is_gather
                && result
                    .rejected_units
                    .iter()
                    .filter(|(_, reason)| *reason == RejectReason::Crowded)
                    .all(|(id, _)| {
                        world
                            .resource::<UnitIndex>()
                            .entity(*id)
                            .and_then(|entity| world.get::<Carry>(entity))
                            .is_some_and(|carry| *carry == Carry::Empty)
                    });
            let (feedback, reject_code) = match (placement, result.reject) {
                (Some((kind, anchor)), Some(reason)) => (
                    format_placement_reject(world, kind, anchor, reason),
                    Some(reason),
                ),
                _ => format_command_result(&result, deposit_full),
            };
            if let Some(request_id) = pending.placement_request_id
                && let Some(mut results) = world.get_resource_mut::<PlacementCommandResults>()
            {
                results.0.insert(
                    request_id,
                    PlacementCommandResult {
                        accepted: result.reject.is_none(),
                        message: feedback.clone(),
                    },
                );
            }
            latest_feedback = Some((feedback, reject_code));
        }
    });

    if let Some((message, reject_code)) = latest_feedback {
        let mut feedback = world.resource_mut::<CommandFeedback>();
        feedback.revision = feedback.revision.wrapping_add(1);
        feedback.message = message;
        feedback.last_reject_code = reject_code;
    }
}

/// Plain words for one typed reject — exhaustive so a new variant cannot
/// reach the status plate as a raw camel-case identifier.
fn reject_text(reason: RejectReason) -> &'static str {
    match reason {
        RejectReason::UnknownUnit => "that unit doesn't exist",
        RejectReason::NotOwned => "that unit isn't yours",
        RejectReason::NotWorker => "that unit isn't a worker",
        RejectReason::Unreachable => "there's no route there",
        RejectReason::Crowded => "too many workers on that job",
        RejectReason::SourceMissing => "that resource is gone",
        RejectReason::BuildingMissing => "that building is gone",
        RejectReason::Locked => "that isn't available yet",
        RejectReason::InsufficientResources => "not enough resources",
        RejectReason::OutOfBounds => "that's outside the map",
        RejectReason::Occupied => "something is in the way",
        RejectReason::WrongProducer => "that building can't make that",
        RejectReason::PopulationFull => "population is full — build a Bunkhouse or Shelter",
        RejectReason::NoSpawnSpace => "there's no room to spawn there",
        RejectReason::NotCombatant => "that unit can't fight",
        RejectReason::TargetMissing => "that target is gone",
        RejectReason::InvalidTarget => "that isn't a valid target",
        RejectReason::SessionLocked => "the match isn't playing",
        RejectReason::Unexplored => "you haven't explored there",
        RejectReason::ExcavationInProgress => "a dig is already under way",
    }
}

fn latest_feedback() -> Message {
    with_app(|app| {
        app.world()
            .get_resource::<CommandFeedback>()
            .map(|feedback| feedback.message.clone())
    })
    .flatten()
    .unwrap_or_else(|| Phrase::new("Bridge unavailable").into())
}

fn reject_phrase(reason: RejectReason) -> Phrase {
    Phrase::new(reject_text(reason))
}

/// The single "Can't build there" wording shared by `placement_preview` and
/// the placement command result. An `Occupied` block names the visible
/// building in the way; a fog-hidden enemy is never named.
fn format_placement_reject(
    world: &World,
    kind: BuildingKind,
    anchor: GridPos,
    reason: RejectReason,
) -> Message {
    // The lookup walks every building, and hovering a preview runs this.
    let blocker = (reason == RejectReason::Occupied)
        .then(|| blocking_building_name(world, kind, anchor))
        .flatten();
    let why = match blocker {
        Some(blocker) => {
            Phrase::new("the {building} is in the way").term("building", Phrase::new(blocker))
        }
        None => reject_phrase(reason),
    };
    Phrase::new("Can't build there: {reason}")
        .term("reason", why)
        .into()
}

/// Display name of the lowest-id visible building overlapping the planned
/// footprint, or `None` when only terrain/units/hidden enemies block it.
fn blocking_building_name(world: &World, kind: BuildingKind, anchor: GridPos) -> Option<String> {
    let spec = building_spec(kind);
    let planned = Footprint::new(anchor, spec.width, spec.height).cells();
    let index = world.get_resource::<BuildingIndex>()?;
    let mut blockers: Vec<(BuildingId, BuildingKind)> = Vec::new();
    for (id, entity) in index.iter() {
        let Some(footprint) = world.get::<Footprint>(*entity) else {
            continue;
        };
        if !footprint.cells().iter().any(|cell| planned.contains(cell)) {
            continue;
        }
        let Some(building) = world.get::<Building>(*entity) else {
            continue;
        };
        if building_hidden_from_local_player(world, *entity) {
            continue;
        }
        blockers.push((*id, building.kind));
    }
    blockers.sort_by_key(|(id, _)| id.0);
    blockers
        .first()
        .map(|(_, kind)| display_name(&kind_name_str(*kind)))
}

/// One reason per refused order: the most common per-unit reason (and among
/// equally common ones the one that comes first in `rejected_units`) words
/// the message and names `last_reject_code`, so the two can't disagree.
/// `deposit_full` marks a Gather order in which every worker refused as
/// `Crowded` was empty-handed — the deposit itself is full, whether or not
/// other workers obeyed. Any other `Crowded` keeps the typed reason (too
/// many builders on a site, a full drop-off); a partly obeyed order says
/// "Some units".
fn format_command_result(
    result: &CommandResult,
    deposit_full: bool,
) -> (Message, Option<RejectReason>) {
    // Single-command rejections (Place/Enqueue/SetRally/Gather-global) name
    // the typed reject code; without this they would read as accepted.
    if let Some(reason) = result.reject {
        return (
            Phrase::new("Can't do that: {reason}")
                .term("reason", reject_phrase(reason))
                .into(),
            Some(reason),
        );
    }

    if result.rejected_units.is_empty() {
        // Single-object commands (PlaceBuilding, enqueue, rally) accept
        // nothing per-unit; a bare "accepted" must not read as
        // "0 unit(s)" and clobber the controller's optimistic status.
        return (
            if result.accepted_units.is_empty() {
                Phrase::new("Command accepted").into()
            } else {
                Phrase::new("Command accepted for {count} unit(s)")
                    .number("count", result.accepted_units.len())
                    .into()
            },
            None,
        );
    }

    // The main reason: the most common, ties taking the earliest first
    // appearance in `rejected_units`.
    let mut counts: Vec<(RejectReason, usize)> = Vec::new();
    for (_, reason) in &result.rejected_units {
        match counts.iter_mut().find(|(seen, _)| seen == reason) {
            Some((_, count)) => *count += 1,
            None => counts.push((*reason, 1)),
        }
    }
    let mut main = counts[0].0;
    let mut best = counts[0].1;
    for (reason, count) in &counts[1..] {
        if *count > best {
            best = *count;
            main = *reason;
        }
    }

    let message = if main == RejectReason::Crowded && deposit_full {
        Phrase::new("That deposit is full").into()
    } else if result.accepted_units.is_empty() {
        Phrase::new("Can't do that: {reason}")
            .term("reason", reject_phrase(main))
            .into()
    } else {
        Phrase::new("Some units can't do that: {reason}")
            .term("reason", reject_phrase(main))
            .into()
    };
    (message, Some(main))
}

// ponytail: advance_sim takes one coarse Time<Fixed>::delta() per tick
// (speed 20 → 1.0 sim-s per 0.05 s tick); sub-step movement/economy inside
// the tick if a high-speed scenario ever shows tunneling or overshoot.
/// The one fixed-step gameplay system: reads the fixed delta and runs the
/// canonical grus-sim `step_tick` order inside a single scoped `GridMap`
/// borrow. Command application runs before it; the route-reject drain and
/// combat-event staging run after it; everything between them is
/// `step_tick`'s contract.
fn advance_sim(world: &mut World) {
    world.resource_mut::<SimTick>().0 += 1;
    let seconds = world.resource::<Time<Fixed>>().delta().as_secs_f32();
    world.resource_scope(|world, mut map: Mut<GridMap>| {
        step_tick(world, &mut map, seconds);
    });
}

fn wave_snapshot_dict(world: &World) -> VarDictionary {
    let state = world
        .get_resource::<WaveState>()
        .copied()
        .unwrap_or_default();
    let incoming_zones: Array<VarDictionary> = state
        .incoming_zones()
        .unwrap_or_default()
        .into_iter()
        .map(|zone| wave_zone_dict(zone, zone.anchor()))
        .collect();
    let live_aliens = live_alien_ids(world, TeamId(2)).len();
    let next_roster: Array<VarDictionary> = next_wave_roster(world)
        .into_iter()
        .map(|(kind, count)| {
            let mut dict = VarDictionary::new();
            dict.set("kind", &kind_name(kind));
            dict.set("count", i64::try_from(count).unwrap_or(i64::MAX));
            dict
        })
        .collect();

    let mut dict = VarDictionary::new();
    dict.set(
        "wave",
        i64::try_from(state.next_wave.saturating_sub(1)).unwrap_or(i64::MAX),
    );
    dict.set(
        "next_wave",
        i64::try_from(state.next_wave).unwrap_or(i64::MAX),
    );
    dict.set("seconds_remaining", state.remaining_seconds());
    // Simulated seconds since Start: the Result bar's match time.
    dict.set("elapsed_seconds", state.elapsed);
    // The full duration of the interval currently counting down: the initial
    // preparation for wave 1, then the regular wave interval. Both come from
    // the Rust wave constants, never a GDScript copy.
    let timer_total_seconds = if state.next_wave <= 1 {
        WAVE_PREPARATION_SECONDS
    } else {
        WAVE_INTERVAL_SECONDS
    };
    dict.set("timer_total_seconds", f64::from(timer_total_seconds));
    dict.set("incoming_zones", &incoming_zones);
    dict.set("next_roster", &next_roster);
    dict.set(
        "live_aliens",
        i64::try_from(live_aliens).unwrap_or(i64::MAX),
    );
    dict
}

fn wave_zone_dict(zone: EntryZone, anchor: GridPos) -> VarDictionary {
    let mut dict = VarDictionary::new();
    dict.set("name", &kind_name(zone));
    dict.set("anchor_x", i64::from(anchor.x));
    dict.set("anchor_y", i64::from(anchor.y));
    dict
}

/// Drains the sim's latest Team-1 worker route-failure reject into the
/// existing feedback channel, so mid-step idles surface as typed codes with
/// a revision bump instead of disappearing silently. Team 2's entries stay
/// in the sim resource: only the human player's rejects surface as — or
/// overwrite — the feedback channel.
fn drain_route_reject_feedback(world: &mut World) {
    let reason = world
        .get_resource_mut::<LastRouteReject>()
        .and_then(|mut slot| slot.0.remove(&TeamId(1)));
    let Some(reason) = reason else {
        return;
    };
    let mut feedback = world.resource_mut::<CommandFeedback>();
    feedback.revision = feedback.revision.wrapping_add(1);
    feedback.message = Phrase::new("Worker can't get there: {reason}")
        .term("reason", reject_phrase(reason))
        .into();
    feedback.last_reject_code = Some(reason);
}

/// Moves the tick's `CombatEvents` into the frame-scoped staging queue so a
/// once-per-rendered-frame drain still sees every strike from a multi-tick
/// frame. Start/Paused ticks instead drop the staging queue: `step_combat`
/// already cleared the per-tick buffer, and undrained leftovers must never
/// replay across a pause as fresh effects. Result keeps the settle tick's
/// staged events for the one Result-frame drain.
fn stage_combat_events(world: &mut World) {
    if matches!(active_phase(world), MatchPhase::Start | MatchPhase::Paused) {
        if let Some(mut staged) = world.get_resource_mut::<StagedCombatEvents>() {
            staged.0.clear();
        }
        return;
    }
    let tick_events = world
        .get_resource_mut::<CombatEvents>()
        .map(|mut events| std::mem::take(&mut events.0))
        .unwrap_or_default();
    if tick_events.is_empty() {
        return;
    }
    let mut staged = world.get_resource_or_insert_with(StagedCombatEvents::default);
    staged.0.extend(tick_events);
    let overflow = staged.0.len().saturating_sub(STAGED_COMBAT_EVENTS_CAP);
    if overflow > 0 {
        staged.0.drain(..overflow);
    }
}

fn job_seconds(job: &ProductionJob) -> f32 {
    match job.kind {
        ProductionKind::Unit(kind) => unit_spec(kind).train_seconds as f32,
    }
}

fn queue_head_remaining_seconds(required: f32, progress: f32, efficiency: f32) -> f32 {
    if required <= 0.0 || efficiency <= 0.0 {
        0.0
    } else {
        (required - progress).max(0.0) / efficiency
    }
}

/// Ceil of the wall-clock seconds a site still needs at its capped arrived
/// builder rate. `-1` while nothing arrived or the phase is frozen (the
/// `queue_remaining` stalled convention), `0` once complete — the HUD never
/// prints a negative ETA.
fn construction_remaining_seconds(
    build_seconds: u32,
    progress_seconds: f32,
    working: usize,
    complete: bool,
    playing: bool,
) -> f64 {
    if complete {
        return 0.0;
    }
    let working = working.min(MAX_BUILDERS_PER_SITE);
    if !playing || working == 0 {
        return -1.0;
    }
    let remaining = (build_seconds as f32 - progress_seconds).max(0.0);
    let seconds_at_rate = remaining / working as f32;
    // Fixed-tick f32 accumulation can sit a few millionths above an exact
    // integer boundary; 1e-4 stays far below the smallest possible nonzero
    // construction-rate quantum (0.0125s at the four-builder cap).
    f64::from((seconds_at_rate - 0.000_1).max(0.0).ceil())
}

fn queue_head_label(job: &ProductionJob) -> String {
    match job.kind {
        ProductionKind::Unit(kind) => format!("{kind:?}"),
    }
}

/// godot-bevy 0.12 pins `Time<Fixed>::overstep_fraction()` to 0 (Godot owns the
/// fixed-step accumulator) and copies Bevy→Godot transforms only once per tick,
/// so the stock path renders unit views one tick stale and unsmoothed. Restore
/// the 0.11 contract: every Update, write the interpolated transform directly
/// to each unit view's Node3D, using Godot's own between-ticks fraction.
fn sync_interpolated_unit_transforms(
    mut units: Query<(&SimPosition, &mut Transform, &GodotNodeHandle), With<Unit>>,
    mut godot: GodotAccess,
) {
    let alpha = Engine::singleton().get_physics_interpolation_fraction() as f32;
    for (position, mut transform, handle) in &mut units {
        let rendered = position.previous.lerp(position.current, alpha);
        // Value gate: idle units re-render the mirrored transform, so skip
        // both the mirror update and the node write until the value moves.
        if transform.translation.x == rendered.x && transform.translation.z == rendered.y {
            continue;
        }
        transform.translation.x = rendered.x;
        transform.translation.z = rendered.y;
        let Some(mut node) = godot.try_get::<Node3D>(*handle) else {
            continue;
        };
        let mut node_transform = node.get_transform();
        node_transform.origin.x = rendered.x;
        node_transform.origin.y = 0.0;
        node_transform.origin.z = rendered.y;
        node.set_transform(node_transform);
    }
}

#[cfg(test)]
mod tests {
    use bevy::prelude::World;
    use grus_sim::GatherProgress;
    use grus_sim::map::{GridMap, GridPos};
    use grus_sim::seed_skirmish;
    use grus_sim::step_heat;
    use grus_sim::{
        AttackCooldown, CombatEvent, CombatTarget, ConstructionState, Dropoff, Excavation,
        IdAllocator, MatchResult, MoveOrder, RESEARCH_BASE_PER_SECOND, Reinforcement,
        ResearchState, Room, UndergroundLevel, WorkerTask, add_research, sorted_unit_ids,
        spawn_unit,
    };

    use super::*;

    #[test]
    fn fog_corners_never_lighten_a_hidden_cell() {
        // 3x3 all Visible except the centre Unexplored: the hidden cell's
        // four corners stay fully dark while the map edges stay clear.
        let (darkness, _) = visibility_presentation_payload(&[2, 2, 2, 2, 0, 2, 2, 2, 2], 3);
        assert_eq!(
            darkness,
            vec![
                0, 0, 0, 0, //
                0, 255, 255, 0, //
                0, 255, 255, 0, //
                0, 0, 0, 0,
            ]
        );
    }

    #[test]
    fn fog_corners_are_clear_away_from_fog_and_use_only_in_map_cells() {
        // Hidden (0,0), every other cell clear: only the four corners
        // touching the hidden cell darken, including the map edge ones.
        let (darkness, _) = visibility_presentation_payload(&[0, 2, 2, 2, 2, 2, 2, 2, 2], 3);
        assert_eq!(
            darkness,
            vec![
                255, 255, 0, 0, //
                255, 255, 0, 0, //
                0, 0, 0, 0, //
                0, 0, 0, 0,
            ]
        );
        // A 1x1 visible map's edge corners look at its one in-map cell only.
        let (edge_darkness, _) = visibility_presentation_payload(&[2], 1);
        assert_eq!(edge_darkness, vec![0, 0, 0, 0]);
    }

    #[test]
    fn fog_corners_take_the_darkest_neighbour_and_keep_minimap_rgb() {
        let (darkness, minimap_rgb) = visibility_presentation_payload(&[0, 2, 1, 0], 2);
        // All three states meet at the centre corner: unknown 255 wins over
        // explored 115 and visible 0; the lone explored-bottom-left corner
        // stays 115 and the lone visible corner 0.
        assert_eq!(darkness, vec![255, 255, 0, 255, 255, 255, 115, 255, 255]);
        assert_eq!(
            minimap_rgb,
            vec![13, 15, 23, 128, 145, 163, 43, 51, 69, 13, 15, 23]
        );
    }

    /// Enqueue parsing accepts only human trainable units; aliens remain in
    /// the full catalogue for simulation and presentation. Building parsing
    /// still walks the complete building table. The tests run engine-free.
    #[test]
    fn unit_kind_parser_accepts_only_the_human_catalogue_names() {
        for kind in UnitKind::HUMAN {
            let name = kind_name_str(kind);
            assert_eq!(parse_unit_kind_str(&name), Some(kind), "{name} must parse");
        }
        for kind in [
            UnitKind::Swarmer,
            UnitKind::Spitter,
            UnitKind::Brute,
            UnitKind::Behemoth,
        ] {
            let name = kind_name_str(kind);
            assert_eq!(parse_unit_kind_str(&name), None, "{name} must not enqueue");
        }
        for retired in [
            "Villager", "Spearman", "Archer", "Cavalry", "worker", "Worker ", "", "Cactus",
        ] {
            assert_eq!(
                parse_unit_kind_str(retired),
                None,
                "retired/foreign name {retired} must reject"
            );
        }
    }

    /// Building names behave the same: every `BuildingKind::ALL` entry
    /// parses — including the seeded-only ResearchCenter, whose placement
    /// rejection lives in the sim (`Locked`), not the parser.
    #[test]
    fn building_kind_parser_accepts_exactly_the_catalogue_names() {
        for kind in BuildingKind::ALL {
            let name = kind_name_str(kind);
            assert_eq!(
                parse_building_kind_str(&name),
                Some(kind),
                "{name} must parse"
            );
        }
        for retired in [
            "House",
            "Storehouse",
            "TownCenter",
            "Farm",
            "ArcheryRange",
            "Stable",
            "bunkhouse",
            "",
        ] {
            assert_eq!(
                parse_building_kind_str(retired),
                None,
                "retired/foreign name {retired} must reject"
            );
        }
    }

    #[test]
    fn lost_gate_cells_payload_flattens_cells_in_order() {
        let mut world = World::new();
        assert!(lost_gate_cells_payload(&world).is_empty());

        world.insert_resource(LostGates(vec![GridPos::new(4, 7), GridPos::new(11, 2)]));
        assert_eq!(lost_gate_cells_payload(&world), vec![4, 7, 11, 2]);
    }

    #[test]
    fn parse_target_kind_accepts_only_the_closed_strings() {
        assert_eq!(
            parse_target_kind_str("unit", 5),
            Some(CombatTarget::Unit(UnitId(5)))
        );
        assert_eq!(
            parse_target_kind_str("building", 2),
            Some(CombatTarget::Building(BuildingId(2)))
        );
        // Everything else rejects at the bridge, including case drift,
        // unknown words, and out-of-range ids.
        assert_eq!(parse_target_kind_str("Unit", 5), None);
        assert_eq!(parse_target_kind_str("cactus", 5), None);
        assert_eq!(parse_target_kind_str("", 5), None);
        assert_eq!(parse_target_kind_str("unit", 0), None);
        assert_eq!(parse_target_kind_str("unit", -5), None);
        assert_eq!(
            parse_target_kind_str("unit", i32::MAX),
            Some(CombatTarget::Unit(UnitId(i32::MAX as u32)))
        );
    }

    #[test]
    fn combat_event_drain_blocks_frozen_but_releases_result() {
        let event = CombatEvent {
            attacker: CombatTarget::Unit(UnitId(1)),
            target: CombatTarget::Unit(UnitId(2)),
            damage: 3,
            position: Vec2::new(4.0, 5.0),
            ranged: true,
            killed: false,
        };
        let mut world = World::new();

        // A frozen session keeps the staged events in place; the drain must
        // not take or replay them.
        for phase in [MatchPhase::Paused, MatchPhase::Start] {
            world.insert_resource(MatchSession { phase });
            world.insert_resource(StagedCombatEvents(vec![event]));
            assert!(take_presentable_events(&mut world).is_empty());
            assert_eq!(world.resource::<StagedCombatEvents>().0.len(), 1);
        }

        // Without a UnitIndex the attacker's existence (and therefore its
        // presentation permission) cannot be verified: the identity is
        // scrubbed to the uniform absent unit while hit feedback survives.
        let mut scrubbed = event;
        scrubbed.attacker = CombatTarget::Unit(UnitId(0));

        // Result releases the settle tick's staged events once — `strike()`
        // records the killing blow and resolves the match in the same fixed
        // tick — and the drained queue stays empty on later Result frames.
        world.insert_resource(MatchSession {
            phase: MatchPhase::Result(MatchResult(TeamId(2))),
        });
        assert_eq!(take_presentable_events(&mut world), vec![scrubbed]);
        assert!(world.resource::<StagedCombatEvents>().0.is_empty());
        assert!(take_presentable_events(&mut world).is_empty());

        // Playing takes the events and leaves the queue empty.
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        world.insert_resource(StagedCombatEvents(vec![event]));
        assert_eq!(take_presentable_events(&mut world), vec![scrubbed]);
        assert!(world.resource::<StagedCombatEvents>().0.is_empty());
        // A missing session reads as Playing (benchmark contract).
        world.remove_resource::<MatchSession>();
        world.insert_resource(StagedCombatEvents(vec![event]));
        assert_eq!(take_presentable_events(&mut world), vec![scrubbed]);
    }

    /// The per-frame drain must see every strike from a multi-tick frame:
    /// staging moves each tick's `CombatEvents` into the queue (the sim's
    /// buffer is cleared on the next tick regardless), frozen ticks drop the
    /// queue instead of letting leftovers replay across a pause, and Result
    /// keeps the settle tick's staged events for the one Result-frame drain.
    #[test]
    fn combat_event_staging_accumulates_ticks_until_the_frame_drains() {
        let event = |id: u32| CombatEvent {
            attacker: CombatTarget::Unit(UnitId(id)),
            target: CombatTarget::Unit(UnitId(100 + id)),
            damage: 3,
            position: Vec2::new(4.0, 5.0),
            ranged: true,
            killed: false,
        };
        let mut world = World::new();
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });

        for id in 1..=3 {
            world.insert_resource(CombatEvents(vec![event(id)]));
            stage_combat_events(&mut world);
        }
        assert!(world.resource::<CombatEvents>().0.is_empty());
        assert_eq!(world.resource::<StagedCombatEvents>().0.len(), 3);

        world.insert_resource(MatchSession {
            phase: MatchPhase::Paused,
        });
        stage_combat_events(&mut world);
        assert!(world.resource::<StagedCombatEvents>().0.is_empty());

        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        world.insert_resource(CombatEvents(vec![event(4)]));
        stage_combat_events(&mut world);
        // The settle tick resolves to Result inside `step_combat`; the stage
        // that same tick keeps its events for the one Result-frame drain.
        world.insert_resource(MatchSession {
            phase: MatchPhase::Result(MatchResult(TeamId(2))),
        });
        world.insert_resource(CombatEvents(vec![event(5)]));
        stage_combat_events(&mut world);
        assert_eq!(
            take_presentable_events(&mut world).len(),
            2,
            "the Result drain must see both the last Playing tick and the settle tick"
        );
        assert!(take_presentable_events(&mut world).is_empty());
    }

    #[test]
    fn combat_event_payload_identity_preserves_unit_and_building_kinds() {
        for (attacker, expected_kind, expected_id) in [
            (CombatTarget::Unit(UnitId(7)), "unit", 7),
            (CombatTarget::Building(BuildingId(8)), "building", 8),
        ] {
            assert_eq!(
                combat_attacker_kind_and_id(attacker),
                (expected_kind, expected_id)
            );
        }
    }

    /// Runtime setup fog: the fixture boots with a fresh `VisibilityMap`, an
    /// initial refresh (revision >= 1), the alien entry anchors Unexplored
    /// and the own start Visible. Restarts and the benchmark reset re-fog
    /// the same way through the shared seed path.
    #[test]
    fn runtime_setup_and_resets_manage_the_visibility_resource() {
        let mut world = World::new();
        setup_fixture(&mut world);

        let revision = world.resource::<VisibilityMap>().revision();
        assert!(
            revision >= 1,
            "initial refresh must have bumped the revision"
        );
        let own_start = MapFixture::team_starts()[0];
        let own_research_center = own_start.research_center_anchor;
        let entry_anchor = EntryZone::North.anchor();
        let map = world.resource::<GridMap>();
        let states = world.resource::<VisibilityMap>().packed_cell_states(
            TeamId(1),
            map.width(),
            map.height(),
        );
        let width = map.width();
        assert_eq!(
            states[(own_research_center.y * width + own_research_center.x) as usize],
            2
        );
        assert_eq!(
            states[(entry_anchor.y * width + entry_anchor.x) as usize],
            0,
            "alien entry anchors must boot Unexplored — runtime is not full-info"
        );

        // A normal restart re-inserts a fresh fogged map.
        reset_fixture_world(&mut world);
        assert!(world.get_resource::<VisibilityMap>().is_some());
        assert!(world.resource::<VisibilityMap>().revision() >= 1);

        // The benchmark reset re-inserts a fresh fogged map too: the mixed
        // workload runs under the same fog rules as the runtime skirmish.
        reset_benchmark_world(&mut world);
        assert!(world.get_resource::<VisibilityMap>().is_some());
        assert!(
            world.resource::<VisibilityMap>().revision() >= 1,
            "the benchmark fog must be refreshed, not a stale empty map"
        );
        // Layout agreement across this test's boot -> restart -> benchmark
        // transition, on the benchmark reset it already runs.
        assert_layout_entries_agree(&world, "benchmark");
    }

    /// Boot and restart both explore the walled city: the inner expansion
    /// deposit 14 is Explored while exterior deposits 23/29 and the alien
    /// entry anchors stay Unexplored. The benchmark seed stays untouched.
    #[test]
    fn boot_and_reset_explore_the_walled_city() {
        let resource_cell = |id: u32| {
            RESOURCES
                .iter()
                .find(|spawn| spawn.id.0 == id)
                .unwrap_or_else(|| panic!("authored deposit {id}"))
                .cell
        };
        let state_at = |world: &World, cell: GridPos| {
            let map = world.resource::<GridMap>();
            let states = world.resource::<VisibilityMap>().packed_cell_states(
                TeamId(1),
                map.width(),
                map.height(),
            );
            states[(cell.y * map.width() + cell.x) as usize]
        };
        let assert_city_explored = |world: &World, where_: &str| {
            assert_eq!(
                state_at(world, resource_cell(14)),
                1,
                "{where_}: inner deposit 14 must boot Explored"
            );
            assert_eq!(
                state_at(world, resource_cell(23)),
                0,
                "{where_}: exterior deposit 23 must stay Unexplored"
            );
            assert_eq!(
                state_at(world, resource_cell(29)),
                0,
                "{where_}: exterior deposit 29 must stay Unexplored"
            );
            assert_eq!(
                state_at(world, EntryZone::North.anchor()),
                0,
                "{where_}: alien entry anchor must stay Unexplored"
            );
        };

        let mut world = World::new();
        setup_fixture(&mut world);
        assert_city_explored(&world, "boot");
        reset_fixture_world(&mut world);
        assert_city_explored(&world, "reset");
        reset_benchmark_world(&mut world);
        assert_eq!(
            state_at(&world, resource_cell(14)),
            0,
            "the benchmark seed must not explore the survival city"
        );
    }

    /// Runtime boot seeds the one authored human core and no passive enemy
    /// base.
    #[test]
    fn setup_fixture_seeds_only_the_authored_human_start() {
        let mut world = World::new();
        setup_fixture(&mut world);
        let start = MapFixture::team_starts()[0];
        assert_eq!(
            research_center_anchor(&world, TeamId(1)),
            start.research_center_anchor,
            "boot seeds the authored human core"
        );
        assert_eq!(
            world.resource::<BuildingIndex>().iter().count(),
            survival_building_count()
        );
        assert!(world.resource::<TeamEconomy>().0.contains_key(&TeamId(1)));
        assert!(!world.resource::<TeamEconomy>().0.contains_key(&TeamId(2)));
    }

    fn research_center_anchor(world: &World, team: TeamId) -> GridPos {
        let entity = world
            .resource::<BuildingIndex>()
            .iter()
            .find_map(|(_, entity)| {
                world
                    .get::<Building>(*entity)
                    .is_some_and(|building| {
                        building.team == team && building.kind == BuildingKind::ResearchCenter
                    })
                    .then_some(*entity)
            })
            .expect("a seeded Research Center per team");
        world.get::<Footprint>(entity).unwrap().anchor
    }

    #[test]
    fn hidden_enemy_attackers_are_scrubbed_but_visible_ones_present() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        // Runtime parity: presentation paths read the GridMap resource.
        world.insert_resource(map.clone());
        world.insert_resource(VisibilityMap::default());
        refresh_visibility(&mut world, &map);
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });

        let event_from = |attacker: CombatTarget| CombatEvent {
            attacker,
            target: CombatTarget::Unit(UnitId(1)),
            damage: 2,
            position: Vec2::new(11.5, 45.5),
            ranged: true,
            killed: false,
        };
        let enemy_at_home = UnitId(5);
        spawn_unit(
            &mut world,
            enemy_at_home,
            TeamId(2),
            map.cell_center(EntryZone::East.anchor()),
            UnitKind::Swarmer,
            unit_spec(UnitKind::Swarmer).speed,
        );
        let seen_cell = Footprint::new(MapFixture::team_starts()[0].research_center_anchor, 4, 4)
            .perimeter_cells()[0];
        let home_anchor = MapFixture::team_starts()[0].research_center_anchor;
        let visible_anchor = GridPos::new(home_anchor.x + 1, home_anchor.y - 2);
        let hidden_anchor =
            GridPos::new(EntryZone::East.anchor().x - 4, EntryZone::East.anchor().y);
        // Enemy towers are seeded directly like the sim's completed-building
        // helper: Team-2 issuers cannot place Gate/GunTurret through the
        // command path at all.
        let seed_attacker_tower = |world: &mut World, map: &mut GridMap, anchor: GridPos| {
            let spec = building_spec(BuildingKind::GunTurret);
            let footprint = Footprint::new(anchor, spec.width, spec.height);
            for cell in footprint.cells() {
                map.set_blocked(cell, true);
            }
            let id = world.resource_mut::<IdAllocator>().allocate_building();
            let entity = world
                .spawn((
                    Building {
                        id,
                        team: TeamId(2),
                        kind: BuildingKind::GunTurret,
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
            world.entity_mut(entity).insert(AttackCooldown::default());
            world.resource_mut::<BuildingIndex>().insert(id, entity);
            id
        };
        let hidden_building = seed_attacker_tower(&mut world, &mut map, hidden_anchor);
        let visible_building = seed_attacker_tower(&mut world, &mut map, visible_anchor);
        refresh_visibility(&mut world, &map);
        world.insert_resource(map.clone());
        let missing = UnitId(999);
        world.insert_resource(StagedCombatEvents(vec![
            event_from(CombatTarget::Unit(UnitId(1))),
            event_from(CombatTarget::Unit(enemy_at_home)),
            event_from(CombatTarget::Unit(missing)),
            event_from(CombatTarget::Building(BuildingId(1))),
            event_from(CombatTarget::Building(hidden_building)),
            event_from(CombatTarget::Building(BuildingId(92))),
            event_from(CombatTarget::Building(visible_building)),
        ]));
        let drained = take_presentable_events(&mut world);
        assert_eq!(
            drained[0].attacker,
            CombatTarget::Unit(UnitId(1)),
            "friendly attacker stays"
        );
        assert_eq!(
            drained[1].attacker,
            CombatTarget::Unit(UnitId(0)),
            "hidden enemy attacker must not expose its stable id"
        );
        assert_eq!(
            drained[1].position,
            event_from(CombatTarget::Unit(enemy_at_home)).position
        );
        assert_eq!(
            drained[2].attacker,
            CombatTarget::Unit(UnitId(0)),
            "missing attacker is scrubbed"
        );
        assert_eq!(
            drained[3].attacker,
            CombatTarget::Building(BuildingId(1)),
            "friendly building attacker stays"
        );
        assert_eq!(
            drained[4].attacker,
            CombatTarget::Unit(UnitId(0)),
            "hidden building ID and kind are both scrubbed"
        );
        assert_eq!(
            drained[5].attacker,
            CombatTarget::Unit(UnitId(0)),
            "missing building attacker is scrubbed"
        );
        assert_eq!(
            drained[6].attacker,
            CombatTarget::Building(visible_building),
            "visible building attacker may present"
        );
        assert_eq!(
            combat_attacker_kind_and_id(drained[4].attacker),
            ("unit", 0),
            "a scrubbed hidden building serializes only the absent unit identity"
        );
        world.remove_resource::<GridMap>();
        world.insert_resource(StagedCombatEvents(vec![event_from(
            CombatTarget::Building(hidden_building),
        )]));
        let drained = take_presentable_events(&mut world);
        assert_eq!(
            drained[0].attacker,
            CombatTarget::Unit(UnitId(0)),
            "building visibility is checked from its footprint without a GridMap resource"
        );
        world.insert_resource(map.clone());
        let dead_building = world
            .resource::<BuildingIndex>()
            .entity(visible_building)
            .unwrap();
        world.get_mut::<Health>(dead_building).unwrap().current = 0;
        world.insert_resource(StagedCombatEvents(vec![event_from(
            CombatTarget::Building(visible_building),
        )]));
        let drained = take_presentable_events(&mut world);
        assert_eq!(
            drained[0].attacker,
            CombatTarget::Unit(UnitId(0)),
            "dead building attacker IDs and kinds are scrubbed"
        );
        assert_eq!(
            combat_attacker_kind_and_id(drained[0].attacker),
            ("unit", 0)
        );

        // March the enemy unit into Team-1 vision — a cell on the immediate
        // perimeter of the authored central Research Center — and its id
        // becomes presentable.
        let enemy_entity = world.resource::<UnitIndex>().entity(enemy_at_home).unwrap();
        world
            .entity_mut(enemy_entity)
            .insert(SimPosition::new(map.cell_center(seen_cell)));
        refresh_visibility(&mut world, &map);
        world.insert_resource(StagedCombatEvents(vec![event_from(CombatTarget::Unit(
            enemy_at_home,
        ))]));
        let drained = take_presentable_events(&mut world);
        assert_eq!(
            drained[0].attacker,
            CombatTarget::Unit(enemy_at_home),
            "a visible enemy attacker may present"
        );
    }

    #[test]
    fn live_aliens_use_fog_and_the_seed_has_no_enemy_building() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        world.insert_resource(VisibilityMap::default());
        refresh_visibility(&mut world, &map);

        let own = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .unwrap();
        assert!(!building_hidden_from_local_player(&world, own));
        assert_eq!(world.resource::<BuildingIndex>().iter().count(), 1);

        // A live alien at the east entry is fog-hidden until a scout reaches it.
        let alien_cell = EntryZone::East.anchor();
        let alien = spawn_unit(
            &mut world,
            UnitId(5),
            TeamId(2),
            map.cell_center(alien_cell),
            UnitKind::Swarmer,
            unit_spec(UnitKind::Swarmer).speed,
        );
        assert!(!visible_to(&world, TeamId(1), alien_cell));

        // A team-1 scout beside the alien clears its cell for presentation.
        let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
        world
            .entity_mut(scout)
            .insert(SimPosition::new(map.cell_center(alien_cell)));
        refresh_visibility(&mut world, &map);
        assert!(visible_to(&world, TeamId(1), alien_cell));
        assert!(world.get::<Unit>(alien).is_some());
    }

    /// HPA-1198 Worker swing state: gathering faces the source and
    /// constructing faces the site, both by footprint center x; walking,
    /// carrying and idle tasks are not working, and neither is a task whose
    /// target no longer exists.
    #[test]
    fn worker_view_state_faces_the_gathered_source_or_built_site() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);

        let (&source, &source_entity) = world.resource::<ResourceIndex>().iter().next().unwrap();
        let source_x = world.get::<Footprint>(source_entity).unwrap().center().x;
        let site_x = {
            let rc = world
                .resource::<BuildingIndex>()
                .entity(BuildingId(1))
                .unwrap();
            world.get::<Footprint>(rc).unwrap().center().x
        };

        let gathering = worker_view_state(&world, &WorkerTask::Gathering { source });
        assert_eq!(gathering.target_x, Some(source_x));
        let building = worker_view_state(
            &world,
            &WorkerTask::Constructing {
                building: BuildingId(1),
                resume: None,
            },
        );
        assert_eq!(building.target_x, Some(site_x));
        for task in [
            WorkerTask::Idle,
            WorkerTask::ToSource {
                source,
                slot: GridPos::new(0, 0),
            },
            WorkerTask::Gathering {
                source: ResourceId(9_999),
            },
            WorkerTask::Constructing {
                building: BuildingId(9_999),
                resume: None,
            },
        ] {
            assert_eq!(worker_view_state(&world, &task).target_x, None, "{task:?}");
        }

        // A frozen session stops the swing; Resume restores the same target.
        let task = WorkerTask::Gathering { source };
        for (phase, expected) in [
            (MatchPhase::Paused, None),
            (MatchPhase::Result(MatchResult(TeamId(2))), None),
            (MatchPhase::Start, None),
            (MatchPhase::Playing, Some(source_x)),
        ] {
            world.insert_resource(MatchSession { phase });
            assert_eq!(
                worker_view_state(&world, &task).target_x,
                expected,
                "{phase:?}"
            );
        }
    }

    /// HPA-1206 Checkpoint A: the shared construction ratio feeds both the
    /// HUD snapshot and the quantized view-state push — complete wins over
    /// a zero build time, a zero build time reports 0%, and out-of-range
    /// elapsed seconds clamp to 0..1.
    #[test]
    fn construction_progress_complete_zero_build_and_clamped_ratio() {
        let incomplete = |progress_seconds: f32| ConstructionState {
            progress_seconds,
            complete: false,
        };
        assert_eq!(construction_progress(&incomplete(0.0), 20), 0.0);
        assert_eq!(construction_progress(&incomplete(5.0), 20), 0.25);
        assert_eq!(construction_progress(&incomplete(20.0), 20), 1.0);
        assert_eq!(
            construction_progress(&incomplete(25.0), 20),
            1.0,
            "over-elapsed incomplete sites clamp to a 1.0 ratio, never beyond"
        );
        assert_eq!(construction_progress(&incomplete(-1.0), 20), 0.0);
        assert_eq!(
            construction_progress(
                &ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
                20
            ),
            1.0,
            "complete reports 1.0 regardless of stored progress"
        );
        assert_eq!(
            construction_progress(&incomplete(5.0), 0),
            0.0,
            "a zero build time is never complete and reports 0%"
        );
        assert_eq!(
            construction_progress(
                &ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
                0
            ),
            1.0,
            "complete wins over a zero build time"
        );
    }

    fn spawn_site_for_view_state(
        world: &mut World,
        id: u32,
        team: TeamId,
        kind: BuildingKind,
        progress_seconds: f32,
        complete: bool,
    ) -> Entity {
        world
            .spawn(Building {
                id: BuildingId(id),
                team,
                kind,
                construction: ConstructionState {
                    progress_seconds,
                    complete,
                },
            })
            .id()
    }

    /// HPA-1206 Checkpoint A: view-state progress quantizes to 20 steps
    /// (5% bands), with complete sites at step 20 (1.0) and every
    /// incomplete site clamped at step 19 (0.95) even when elapsed seconds
    /// reach or exceed build time.
    #[test]
    fn building_view_state_quantizes_progress_into_twenty_steps() {
        let mut world = World::new();
        let depot_build_seconds = building_spec(BuildingKind::Depot).build_seconds;
        assert_eq!(depot_build_seconds, 20);

        let step = |world: &mut World, progress_seconds: f32, complete: bool| -> u8 {
            let entity = spawn_site_for_view_state(
                world,
                10,
                TeamId(1),
                BuildingKind::Depot,
                progress_seconds,
                complete,
            );
            let state = building_view_state(world, entity).expect("spawned site has a state");
            assert_eq!(state.complete, complete);
            state.progress_step
        };

        assert_eq!(step(&mut world, 0.0, false), 0, "0%");
        assert_eq!(step(&mut world, 5.0, false), 5, "25%");
        assert_eq!(step(&mut world, 10.0, false), 10, "50%");
        assert_eq!(
            step(&mut world, 19.999, false),
            19,
            "just under 100% clamps to step 19"
        );
        assert_eq!(
            step(&mut world, 20.0, false),
            19,
            "elapsed == build_seconds while incomplete still caps at 0.95"
        );
        assert_eq!(
            step(&mut world, 25.0, false),
            19,
            "over-elapsed incomplete sites stay capped at 0.95"
        );
        assert_eq!(
            step(&mut world, 0.0, true),
            CONSTRUCTION_PROGRESS_STEPS,
            "completion is the exact step 20 (1.0)"
        );

        let zero_build = spawn_site_for_view_state(
            &mut world,
            11,
            TeamId(1),
            BuildingKind::ResearchCenter,
            0.0,
            false,
        );
        assert_eq!(building_spec(BuildingKind::ResearchCenter).build_seconds, 0);
        assert_eq!(
            building_view_state(&mut world, zero_build)
                .expect("zero-build site has a state")
                .progress_step,
            0,
            "a zero build time reports 0% until completion"
        );
    }

    /// HPA-1206 Checkpoint A: the value gate compares the full quantized
    /// state, so distinct elapsed seconds within one 5% band are equal and
    /// crossing a band boundary produces a new state.
    #[test]
    fn building_view_state_ignores_progress_within_a_five_percent_band() {
        let mut world = World::new();
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        let entity =
            spawn_site_for_view_state(&mut world, 20, TeamId(1), BuildingKind::Depot, 5.1, false);
        let first = building_view_state(&mut world, entity).unwrap();
        assert_eq!(first.progress_step, 5);

        world
            .get_mut::<Building>(entity)
            .unwrap()
            .construction
            .progress_seconds = 5.9;
        let same_band = building_view_state(&mut world, entity).unwrap();
        assert_eq!(first.progress_step, same_band.progress_step);
        assert_eq!(
            first, same_band,
            "two elapsed values inside one 5% band share the same view state"
        );

        world
            .get_mut::<Building>(entity)
            .unwrap()
            .construction
            .progress_seconds = 6.1;
        let next_band = building_view_state(&mut world, entity).unwrap();
        assert_eq!(next_band.progress_step, 6);
        assert_ne!(
            first, next_band,
            "crossing a 5% band boundary must produce a new view state"
        );
    }

    /// HPA-1206 Checkpoint A: `actively_building` follows the same
    /// working-builder rule as the HUD `working_builder_count` (only
    /// arrived `Constructing` workers) and stops in every non-Playing
    /// session phase and on completion.
    #[test]
    fn building_view_state_tracks_active_builder_and_session_gate() {
        let mut world = World::new();
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        let site = spawn_site_for_view_state(
            &mut world,
            30,
            TeamId(1),
            BuildingKind::Bunkhouse,
            0.0,
            false,
        );
        let state =
            |world: &mut World| building_view_state(world, site).expect("the site keeps its state");
        assert!(!state(&mut world).building, "an idle site has no dust");

        let worker = world
            .spawn((
                Unit {
                    id: UnitId(50),
                    team: TeamId(1),
                    kind: UnitKind::Worker,
                    speed: 6.0,
                },
                WorkerTask::Constructing {
                    building: BuildingId(30),
                    resume: None,
                },
            ))
            .id();
        assert!(
            state(&mut world).building,
            "an arrived Constructing worker is active"
        );

        world.entity_mut(worker).insert(WorkerTask::ToConstruction {
            building: BuildingId(30),
            slot: GridPos::new(0, 0),
            resume: None,
        });
        assert!(
            !state(&mut world).building,
            "a walking builder is assigned but not actively building"
        );

        world.entity_mut(worker).insert(WorkerTask::Idle);
        assert!(!state(&mut world).building, "an idle worker does not build");

        world.entity_mut(worker).insert(WorkerTask::Constructing {
            building: BuildingId(30),
            resume: None,
        });
        for phase in [
            MatchPhase::Start,
            MatchPhase::Paused,
            MatchPhase::Result(MatchResult(TeamId(2))),
        ] {
            world.insert_resource(MatchSession { phase });
            assert!(
                !state(&mut world).building,
                "{phase:?} stops active-builder feedback"
            );
        }
        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        assert!(
            state(&mut world).building,
            "Resume restores active-builder feedback"
        );

        // Completion short-circuits the worker census: an arrived builder
        // still targeting the finished site never reports active.
        world
            .get_mut::<Building>(site)
            .unwrap()
            .construction
            .complete = true;
        let complete = state(&mut world);
        assert!(complete.complete);
        assert_eq!(complete.progress_step, CONSTRUCTION_PROGRESS_STEPS);
        assert!(
            !complete.building,
            "completed sites never report active builders"
        );
    }

    /// A visible enemy construction site may report its public construction
    /// state, but its builder census belongs to Team 1 only: enemy workers
    /// can walk through fog, so counting them here would leak their staffing
    /// through an otherwise legitimate snapshot.
    #[test]
    fn enemy_snapshot_builder_census_is_suppressed() {
        let mut world = World::new();
        let enemy_worker = world
            .spawn((
                Unit {
                    id: UnitId(50),
                    team: TeamId(2),
                    kind: UnitKind::Worker,
                    speed: 6.0,
                },
                WorkerTask::Constructing {
                    building: BuildingId(50),
                    resume: None,
                },
            ))
            .id();
        assert!(world.get::<Unit>(enemy_worker).is_some());
        world.spawn((
            Unit {
                id: UnitId(1),
                team: TeamId(1),
                kind: UnitKind::Worker,
                speed: 6.0,
            },
            WorkerTask::Constructing {
                building: BuildingId(10),
                resume: None,
            },
        ));

        assert_eq!(
            snapshot_builder_counts(&mut world, TeamId(2), BuildingId(50), false),
            (0, 0)
        );
        assert_eq!(
            snapshot_builder_counts(&mut world, TeamId(1), BuildingId(10), true),
            (0, 0),
            "completed buildings report zero builders without scanning worker tasks"
        );
        assert_eq!(
            snapshot_builder_counts(&mut world, TeamId(1), BuildingId(10), false),
            (1, 1),
            "the local player's own census stays live"
        );
    }

    /// The snapshot health read is the sim's authoritative `Health`, not
    /// a view ratio: a seeded building reports full current health, and
    /// damage applied to the component is visible immediately.
    #[test]
    fn building_health_reads_the_authoritative_component() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        let rc = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .expect("seeded Research Center");
        let (current, max) = building_health(&world, rc);
        assert_eq!(current, max, "a fresh seeded building is at full health");
        assert!(max > 0);
        world.get_mut::<Health>(rc).unwrap().current -= 1;
        assert_eq!(building_health(&world, rc), (max - 1, max));
    }

    /// Stats come from the live `Health` component (crowded waves raise it per
    /// spawn) and only for units the local player can see.
    #[test]
    fn unit_stats_reads_live_health_and_hides_fogged_or_dead_units() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        world.insert_resource(map.clone());
        world.insert_resource(VisibilityMap::default());
        refresh_visibility(&mut world, &map);

        assert_eq!(
            unit_stats(&world, 1),
            Some(UnitStats {
                kind: UnitKind::Worker,
                team: TeamId(1),
                health: 50,
                max_health: 50,
                damage: 0,
            })
        );

        let alien_cell = EntryZone::East.anchor();
        let alien = spawn_unit(
            &mut world,
            UnitId(5),
            TeamId(2),
            map.cell_center(alien_cell),
            UnitKind::Swarmer,
            unit_spec(UnitKind::Swarmer).speed,
        );
        world.entity_mut(alien).insert(Health {
            current: 90,
            max: 120,
        });
        assert_eq!(unit_stats(&world, 5), None, "fog hides the alien");

        let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
        world
            .entity_mut(scout)
            .insert(SimPosition::new(map.cell_center(alien_cell)));
        refresh_visibility(&mut world, &map);
        assert_eq!(
            unit_stats(&world, 5),
            Some(UnitStats {
                kind: UnitKind::Swarmer,
                team: TeamId(2),
                health: 90,
                max_health: 120,
                damage: 6,
            })
        );

        world.get_mut::<Health>(alien).unwrap().current = 0;
        assert_eq!(unit_stats(&world, 5), None, "dead");
        assert_eq!(unit_stats(&world, 999), None, "missing");
        assert_eq!(unit_stats(&world, -1), None, "negative id");
    }

    /// The enemy branch of the building fog gate: with the Team-2 base gone,
    /// only this test keeps a hostile building exercising
    /// `building_hidden_from_local_player` — hidden under fog, revealed when
    /// a team-1 scout reaches its footprint.
    #[test]
    fn enemy_building_is_fog_gated_until_scouted() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        world.insert_resource(VisibilityMap::default());
        refresh_visibility(&mut world, &map);

        // A completed enemy Depot at the east entry — far outside team-1
        // vision. It needs no BuildingIndex entry: the gate reads only the
        // entity's components.
        let spec = building_spec(BuildingKind::Depot);
        let enemy = world
            .spawn((
                Building {
                    id: BuildingId(50),
                    team: TeamId(2),
                    kind: BuildingKind::Depot,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: true,
                    },
                },
                Footprint::new(EntryZone::East.anchor(), spec.width, spec.height),
                Health {
                    current: spec.max_health,
                    max: spec.max_health,
                },
            ))
            .id();
        assert!(building_hidden_from_local_player(&world, enemy));

        // A team-1 scout beside it reveals the footprint: the gate opens.
        let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
        world
            .entity_mut(scout)
            .insert(SimPosition::new(map.cell_center(EntryZone::East.anchor())));
        refresh_visibility(&mut world, &map);
        assert!(!building_hidden_from_local_player(&world, enemy));
    }

    #[test]
    fn idle_workers_exclude_units_with_move_orders() {
        let mut world = World::new();
        let map = GridMap::new(16, 16);
        let idle = spawn_unit(
            &mut world,
            UnitId(1),
            TeamId(1),
            Vec2::new(1.5, 1.5),
            UnitKind::Worker,
            6.0,
        );
        world
            .entity_mut(idle)
            .insert((WorkerTask::Idle, GatherProgress::default()));
        let moving = spawn_unit(
            &mut world,
            UnitId(2),
            TeamId(1),
            Vec2::new(2.5, 1.5),
            UnitKind::Worker,
            6.0,
        );
        world.entity_mut(moving).insert((
            WorkerTask::Idle,
            GatherProgress::default(),
            MoveOrder {
                waypoints: vec![map.cell_center(GridPos::new(8, 8))],
                next: 0,
                goal: GridPos::new(8, 8),
                map_revision: map.revision(),
                last_failed_replan: None,
                confine: None,
            },
        ));
        let gathering = spawn_unit(
            &mut world,
            UnitId(3),
            TeamId(1),
            Vec2::new(3.5, 1.5),
            UnitKind::Worker,
            6.0,
        );
        world.entity_mut(gathering).insert((
            WorkerTask::Gathering {
                source: ResourceId(1),
            },
            GatherProgress::default(),
        ));
        spawn_unit(
            &mut world,
            UnitId(4),
            TeamId(1),
            Vec2::new(4.5, 1.5),
            UnitKind::Guard,
            6.0,
        );

        assert_eq!(idle_worker_ids(&world, TeamId(1)), vec![UnitId(1)]);
    }

    #[test]
    fn building_view_transform_centers_and_scales_to_the_footprint() {
        // A 4×4 Research Center at (12, 46) renders around (14, 48) — not the
        // anchor's cell center — and the unit box scales to the footprint.
        let research_center = building_view_transform(&Footprint::new(GridPos::new(12, 46), 4, 4));
        assert_eq!(research_center.translation, Vec3::new(14.0, 0.0, 48.0));
        assert_eq!(research_center.scale, Vec3::new(4.0, 1.0, 4.0));

        let bunkhouse = building_view_transform(&Footprint::new(GridPos::new(13, 10), 2, 2));
        assert_eq!(bunkhouse.translation, Vec3::new(14.0, 0.0, 11.0));
        assert_eq!(bunkhouse.scale, Vec3::new(2.0, 1.0, 2.0));
    }

    #[test]
    fn command_feedback_names_typed_rejects_and_bare_accepts() {
        // Single-object commands accept nothing per-unit: a bare "accepted"
        // rather than "0 unit(s)", and no reject code.
        assert_eq!(
            format_command_result(&CommandResult::default(), false),
            (Message::from(Phrase::new("Command accepted")), None)
        );
        assert_eq!(
            format_command_result(
                &CommandResult {
                    reject: Some(RejectReason::Occupied),
                    ..CommandResult::default()
                },
                false
            ),
            (
                Message::from(
                    Phrase::new("Can't do that: {reason}")
                        .term("reason", reject_phrase(RejectReason::Occupied))
                ),
                Some(RejectReason::Occupied)
            )
        );
        assert_eq!(
            format_command_result(
                &CommandResult {
                    accepted_units: vec![UnitId(1), UnitId(2)],
                    ..CommandResult::default()
                },
                false
            ),
            (
                Message::from(
                    Phrase::new("Command accepted for {count} unit(s)").number("count", 2)
                ),
                None
            )
        );
        // Every unit refused with one reason: the plain sentence without a
        // count.
        assert_eq!(
            format_command_result(
                &CommandResult {
                    rejected_units: vec![
                        (UnitId(1), RejectReason::Unreachable),
                        (UnitId(2), RejectReason::Unreachable),
                    ],
                    ..CommandResult::default()
                },
                false
            )
            .0
            .to_string(),
            "Can't do that: there's no route there"
        );
        // The full-deposit sentence replaces the typed Crowded wording,
        // whether or not other workers obeyed.
        assert_eq!(
            format_command_result(
                &CommandResult {
                    accepted_units: vec![UnitId(2)],
                    rejected_units: vec![(UnitId(1), RejectReason::Crowded)],
                    ..CommandResult::default()
                },
                true
            )
            .0
            .to_string(),
            "That deposit is full"
        );
        // A partly refused order says "Some units"; a fully refused one the
        // plain "Can't do that".
        let (partial, _) = format_command_result(
            &CommandResult {
                accepted_units: vec![UnitId(3)],
                rejected_units: vec![(UnitId(1), RejectReason::NotWorker)],
                ..CommandResult::default()
            },
            false,
        );
        assert_eq!(
            partial.to_string(),
            "Some units can't do that: that unit isn't a worker"
        );
        let (full, _) = format_command_result(
            &CommandResult {
                rejected_units: vec![(UnitId(1), RejectReason::NotWorker)],
                ..CommandResult::default()
            },
            false,
        );
        assert_eq!(full.to_string(), "Can't do that: that unit isn't a worker");
    }

    /// The main reason is the most common one, and `last_reject_code` names
    /// the same reason. A tie takes the earliest of the tied reasons in
    /// `rejected_units`, even when the first refused unit carries a rarer
    /// one.
    #[test]
    fn command_feedback_picks_the_most_common_reason_and_earliest_tie() {
        // Most common wins also when it isn't the first.
        let (message, code) = format_command_result(
            &CommandResult {
                rejected_units: vec![
                    (UnitId(1), RejectReason::Unreachable),
                    (UnitId(2), RejectReason::Crowded),
                    (UnitId(3), RejectReason::Crowded),
                ],
                ..CommandResult::default()
            },
            false,
        );
        assert_eq!(
            message.to_string(),
            "Can't do that: too many workers on that job"
        );
        assert_eq!(code, Some(RejectReason::Crowded));
        // Tie 2–2: Crowded appears before Unreachable, so the first refused
        // unit's rarer NotWorker loses to the tied pair's earliest member.
        let (message, code) = format_command_result(
            &CommandResult {
                rejected_units: vec![
                    (UnitId(1), RejectReason::NotWorker),
                    (UnitId(2), RejectReason::Crowded),
                    (UnitId(3), RejectReason::Crowded),
                    (UnitId(4), RejectReason::Unreachable),
                    (UnitId(5), RejectReason::Unreachable),
                ],
                ..CommandResult::default()
            },
            false,
        );
        assert_eq!(
            message.to_string(),
            "Can't do that: too many workers on that job"
        );
        assert_eq!(code, Some(RejectReason::Crowded));
        // A set full-deposit flag without a Crowded reason changes nothing.
        let (message, code) = format_command_result(
            &CommandResult {
                rejected_units: vec![(UnitId(1), RejectReason::Unreachable)],
                ..CommandResult::default()
            },
            true,
        );
        assert_eq!(message.to_string(), "Can't do that: there's no route there");
        assert_eq!(code, Some(RejectReason::Unreachable));
    }

    /// Too many builders on a site refuse as `Crowded` with the typed
    /// wording — the full-deposit sentence is only for empty-handed
    /// gatherers.
    #[test]
    fn too_many_builders_still_say_too_many_workers() {
        let (message, code) = format_command_result(
            &CommandResult {
                rejected_units: vec![
                    (UnitId(1), RejectReason::Crowded),
                    (UnitId(2), RejectReason::Crowded),
                ],
                ..CommandResult::default()
            },
            false,
        );
        assert_eq!(
            message.to_string(),
            "Can't do that: too many workers on that job"
        );
        assert_eq!(code, Some(RejectReason::Crowded));
    }

    #[test]
    fn display_name_splits_camel_case_identifiers() {
        assert_eq!(display_name("ResearchCenter"), "Research Center");
        assert_eq!(display_name("GunTurret"), "Gun Turret");
        assert_eq!(display_name("CoalFurnace"), "Coal Furnace");
        assert_eq!(display_name("Worker"), "Worker");
    }

    #[test]
    fn reject_text_is_plain_words_for_every_variant() {
        const ALL: [RejectReason; 20] = [
            RejectReason::UnknownUnit,
            RejectReason::NotOwned,
            RejectReason::NotWorker,
            RejectReason::Unreachable,
            RejectReason::Crowded,
            RejectReason::SourceMissing,
            RejectReason::BuildingMissing,
            RejectReason::Locked,
            RejectReason::InsufficientResources,
            RejectReason::OutOfBounds,
            RejectReason::Occupied,
            RejectReason::WrongProducer,
            RejectReason::PopulationFull,
            RejectReason::NoSpawnSpace,
            RejectReason::NotCombatant,
            RejectReason::TargetMissing,
            RejectReason::InvalidTarget,
            RejectReason::SessionLocked,
            RejectReason::Unexplored,
            RejectReason::ExcavationInProgress,
        ];
        assert_eq!(
            reject_text(RejectReason::InsufficientResources),
            "not enough resources"
        );
        assert_eq!(
            reject_text(RejectReason::Occupied),
            "something is in the way"
        );
        assert_eq!(
            reject_text(RejectReason::Unexplored),
            "you haven't explored there"
        );
        assert_eq!(
            reject_text(RejectReason::PopulationFull),
            "population is full — build a Bunkhouse or Shelter"
        );
        for reason in ALL {
            let text = reject_text(reason);
            assert!(!text.is_empty(), "{reason:?} has no reject text");
            assert!(
                !contains_camel_case_identifier(text),
                "{reason:?} leaks a camel-case identifier: {text}"
            );
        }
    }

    fn contains_camel_case_identifier(text: &str) -> bool {
        text.split(|c: char| !c.is_ascii_alphanumeric())
            .any(|word| {
                word.chars().any(|c| c.is_ascii_lowercase())
                    && word.chars().skip(1).any(|c| c.is_ascii_uppercase())
            })
    }

    /// `format_placement_reject` shares the "Can't build there" wording,
    /// names a visible blocking building, and never names a fog-hidden one.
    #[test]
    fn placement_reject_names_visible_blocker_and_hides_fog_hidden_one() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        world.insert_resource(VisibilityMap::default());
        refresh_visibility(&mut world, &map);

        let core = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .expect("seeded Research Center");
        let core_anchor = world.get::<Footprint>(core).unwrap().anchor;
        assert_eq!(
            format_placement_reject(
                &world,
                BuildingKind::Bunkhouse,
                core_anchor,
                RejectReason::Occupied
            )
            .to_string(),
            "Can't build there: the Research Center is in the way"
        );
        assert_eq!(
            format_placement_reject(
                &world,
                BuildingKind::Bunkhouse,
                GridPos::new(-1, -1),
                RejectReason::OutOfBounds
            )
            .to_string(),
            "Can't build there: that's outside the map"
        );
        assert_eq!(
            format_placement_reject(
                &world,
                BuildingKind::Bunkhouse,
                GridPos::new(10, 10),
                RejectReason::Unexplored
            )
            .to_string(),
            "Can't build there: you haven't explored there"
        );

        let spec = building_spec(BuildingKind::Depot);
        let enemy_anchor = EntryZone::East.anchor();
        let enemy = world
            .spawn((
                Building {
                    id: BuildingId(50),
                    team: TeamId(2),
                    kind: BuildingKind::Depot,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: true,
                    },
                },
                Footprint::new(enemy_anchor, spec.width, spec.height),
            ))
            .id();
        world
            .resource_mut::<BuildingIndex>()
            .insert(BuildingId(50), enemy);
        assert!(building_hidden_from_local_player(&world, enemy));
        let hidden_text = format_placement_reject(
            &world,
            BuildingKind::Bunkhouse,
            enemy_anchor,
            RejectReason::Occupied,
        )
        .to_string();
        assert_eq!(hidden_text, "Can't build there: something is in the way");
        assert!(!hidden_text.contains("Depot"));

        let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
        world
            .entity_mut(scout)
            .insert(SimPosition::new(map.cell_center(enemy_anchor)));
        refresh_visibility(&mut world, &map);
        assert!(!building_hidden_from_local_player(&world, enemy));
        assert_eq!(
            format_placement_reject(
                &world,
                BuildingKind::Bunkhouse,
                enemy_anchor,
                RejectReason::Occupied
            )
            .to_string(),
            "Can't build there: the Depot is in the way"
        );
    }

    /// A batch resume with a Guard and a Worker against a full site: the two
    /// rejection reasons tie at one each, so the earliest in
    /// `rejected_units` — the sorted-first Guard's `NotWorker` — words the
    /// message and names `last_reject_code`.
    #[test]
    fn batch_resume_feedback_names_earliest_tied_reason_and_code() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        world.insert_resource(PendingCommands::default());
        world.insert_resource(PlacementCommandResults::default());
        world.insert_resource(CommandFeedback::default());

        // A full, incomplete friendly site: the census counts live tasks, so
        // the fixture's four workers are assigned to a synthetic site.
        let site = world
            .spawn((
                Building {
                    id: BuildingId(99),
                    team: TeamId(1),
                    kind: BuildingKind::Wall,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: false,
                    },
                },
                Footprint::new(GridPos::new(40, 40), 1, 1),
            ))
            .id();
        world
            .resource_mut::<BuildingIndex>()
            .insert(BuildingId(99), site);
        let builders: Vec<Entity> = world
            .resource::<UnitIndex>()
            .iter()
            .map(|(_, entity)| *entity)
            .collect();
        for entity in builders {
            world.entity_mut(entity).insert(WorkerTask::ToConstruction {
                building: BuildingId(99),
                slot: GridPos::new(39, 40),
                resume: None,
            });
        }
        spawn_unit(
            &mut world,
            UnitId(5),
            TeamId(1),
            Vec2::new(58.5, 45.5),
            UnitKind::Guard,
            unit_spec(UnitKind::Guard).speed,
        );
        let worker = spawn_unit(
            &mut world,
            UnitId(6),
            TeamId(1),
            Vec2::new(59.5, 45.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world
            .entity_mut(worker)
            .insert((Carry::Empty, WorkerTask::Idle));

        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::ResumeConstruction {
                    issuer: TeamId(1),
                    workers: vec![UnitId(5), UnitId(6)],
                    building: BuildingId(99),
                },
                placement_request_id: None,
            });
        apply_pending_commands(&mut world);

        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(
            feedback.message.to_string(),
            "Can't do that: that unit isn't a worker",
            "a 1-1 tie words the message with the earliest tied reason"
        );
        assert_eq!(
            feedback.last_reject_code,
            Some(RejectReason::NotWorker),
            "last_reject_code names the same earliest tied rejection"
        );
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    }

    /// Too many builders on a full site refuse through the real command
    /// path with the typed `Crowded` wording and code — even though every
    /// refused builder is empty-handed, the Gather-only full-deposit
    /// sentence must not fire. Dropping `is_gather` from the deposit-full
    /// flag fails this test.
    #[test]
    fn full_site_builder_crowded_keeps_the_typed_wording_on_the_real_path() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        world.insert_resource(PendingCommands::default());
        world.insert_resource(CommandFeedback::default());

        // A full, incomplete friendly site: the census counts live tasks, so
        // the fixture's four workers are assigned to the synthetic site.
        let site = world
            .spawn((
                Building {
                    id: BuildingId(99),
                    team: TeamId(1),
                    kind: BuildingKind::Wall,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: false,
                    },
                },
                Footprint::new(GridPos::new(40, 40), 1, 1),
            ))
            .id();
        world
            .resource_mut::<BuildingIndex>()
            .insert(BuildingId(99), site);
        let builders: Vec<Entity> = world
            .resource::<UnitIndex>()
            .iter()
            .map(|(_, entity)| *entity)
            .collect();
        for entity in builders {
            world.entity_mut(entity).insert(WorkerTask::ToConstruction {
                building: BuildingId(99),
                slot: GridPos::new(39, 40),
                resume: None,
            });
        }
        let worker = spawn_unit(
            &mut world,
            UnitId(6),
            TeamId(1),
            Vec2::new(59.5, 45.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world
            .entity_mut(worker)
            .insert((Carry::Empty, WorkerTask::Idle));

        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::ResumeConstruction {
                    issuer: TeamId(1),
                    workers: vec![UnitId(6)],
                    building: BuildingId(99),
                },
                placement_request_id: None,
            });
        apply_pending_commands(&mut world);

        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(
            feedback.message.to_string(),
            "Can't do that: too many workers on that job",
            "a non-Gather Crowded refusal keeps the typed wording even with every refused builder empty-handed"
        );
        assert_eq!(
            feedback.last_reject_code,
            Some(RejectReason::Crowded),
            "last_reject_code names the same Crowded reason"
        );
        // The refusal left the worker untouched: still empty-handed and idle.
        assert_eq!(world.get::<Carry>(worker), Some(&Carry::Empty));
        assert_eq!(world.get::<WorkerTask>(worker), Some(&WorkerTask::Idle));
    }

    /// The authored deposit cell for a `ResourceId`, read from the fixture
    /// table — never a copied coordinate.
    fn deposit_cell(id: u32) -> GridPos {
        MapFixture::battlefield()
            .resources
            .iter()
            .find(|spawn| spawn.id == ResourceId(id))
            .map(|spawn| spawn.cell)
            .expect("authored deposit")
    }

    /// One empty-handed worker spawned idle at `cell`.
    fn spawn_idle_worker(world: &mut World, id: u32, map: &GridMap, cell: GridPos) {
        let worker = spawn_unit(
            world,
            UnitId(id),
            TeamId(1),
            map.cell_center(cell),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world
            .entity_mut(worker)
            .insert((Carry::Empty, WorkerTask::Idle));
    }

    /// A Gather command queued and applied through the real bridge path;
    /// the published feedback is returned.
    fn gather_feedback(
        world: &mut World,
        workers: Vec<u32>,
        source: u32,
    ) -> (String, Option<RejectReason>) {
        world.insert_resource(PendingCommands::default());
        world.insert_resource(CommandFeedback::default());
        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::Gather {
                    issuer: TeamId(1),
                    workers: workers.into_iter().map(UnitId).collect(),
                    source: ResourceId(source),
                },
                placement_request_id: None,
            });
        apply_pending_commands(world);
        let feedback = world.resource::<CommandFeedback>();
        (feedback.message.to_string(), feedback.last_reject_code)
    }

    /// Nine empty-handed workers sent to one deposit through the real
    /// command path: eight take the deposit's eight perimeter slots, and
    /// the refusal names the full deposit — with obeying workers, no count.
    #[test]
    fn crowded_gather_names_the_full_deposit_when_workers_obey() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        let map = world.resource::<GridMap>().clone();
        let cell = deposit_cell(4);
        // Five extra empty-handed workers south-east of the deposit, clear
        // of its eight perimeter slots.
        for id in 5..=9 {
            spawn_idle_worker(&mut world, id, &map, GridPos::new(cell.x + 3, cell.y + 3));
        }

        let (message, code) = gather_feedback(&mut world, (1..=9).collect(), 4);

        // Eight workers actually obeyed — their tasks name the deposit;
        // the ninth found every perimeter slot taken and refused.
        let obeying = (1..=9)
            .filter(|id| {
                matches!(
                    world
                        .resource::<UnitIndex>()
                        .entity(UnitId(*id))
                        .and_then(|entity| world.get::<WorkerTask>(entity)),
                    Some(
                        WorkerTask::ToSource {
                            source: ResourceId(4),
                            ..
                        } | WorkerTask::Gathering {
                            source: ResourceId(4),
                        },
                    )
                )
            })
            .count();
        assert_eq!(obeying, 8, "eight workers must actually obey the gather");
        assert_eq!(message, "That deposit is full");
        assert_eq!(code, Some(RejectReason::Crowded));
    }

    /// A deposit whose eight perimeter slots are all taken refuses every
    /// sent worker with the same full-deposit sentence.
    #[test]
    fn crowded_gather_names_the_full_deposit_when_nobody_obeys() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        let map = world.resource::<GridMap>().clone();
        let cell = deposit_cell(4);
        // Eight dummy workers hold the deposit's whole perimeter.
        for (index, slot) in Footprint::new(cell, 1, 1)
            .perimeter_cells()
            .into_iter()
            .enumerate()
        {
            spawn_idle_worker(&mut world, 5 + index as u32, &map, slot);
        }

        let (message, code) = gather_feedback(&mut world, vec![1, 2], 4);

        assert_eq!(message, "That deposit is full");
        assert_eq!(code, Some(RejectReason::Crowded));
    }

    /// A worker already carrying Food sent to an open Scrap deposit while
    /// every place at the drop-offs is taken refuses as `Crowded` for the
    /// drop-off, so the message keeps the typed wording and never names the
    /// deposit. With an empty-handed sibling refused on the full deposit,
    /// the mixed refusal does not name the deposit either.
    #[test]
    fn carrying_worker_crowded_at_the_dropoffs_keeps_the_typed_wording() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        let map = world.resource::<GridMap>().clone();
        // One 1x1 Dropoff is the only drop-off left, and its eight perimeter
        // slots are held: a carrying worker has nowhere to deposit.
        let dropoffs: Vec<Entity> = world
            .resource::<BuildingIndex>()
            .iter()
            .filter(|(_, entity)| world.get::<Dropoff>(**entity).is_some())
            .map(|(_, entity)| *entity)
            .collect();
        for entity in dropoffs {
            world.entity_mut(entity).remove::<Dropoff>();
        }
        let depot_cell = GridPos::new(12, 9);
        let depot = world
            .spawn((
                Building {
                    id: BuildingId(99),
                    team: TeamId(1),
                    kind: BuildingKind::Depot,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: true,
                    },
                },
                Footprint::new(depot_cell, 1, 1),
                Dropoff { team: TeamId(1) },
            ))
            .id();
        world
            .resource_mut::<BuildingIndex>()
            .insert(BuildingId(99), depot);
        for (index, slot) in Footprint::new(depot_cell, 1, 1)
            .perimeter_cells()
            .into_iter()
            .enumerate()
        {
            spawn_idle_worker(&mut world, 5 + index as u32, &map, slot);
        }
        let carrying = spawn_unit(
            &mut world,
            UnitId(22),
            TeamId(1),
            map.cell_center(GridPos::new(9, 9)),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
        world.entity_mut(carrying).insert((
            Carry::Holding {
                kind: ResourceKind::Food,
                amount: std::num::NonZeroU32::new(5).expect("non-zero carry"),
            },
            WorkerTask::Idle,
        ));

        // The deposit itself is open, so only the full drop-off can refuse.
        let (message, code) = gather_feedback(&mut world, vec![22], 4);
        assert_eq!(message, "Can't do that: too many workers on that job");
        assert_eq!(code, Some(RejectReason::Crowded));
        assert!(!message.contains("deposit"));

        // The mixed batch: an empty-handed worker refused on the now-full
        // deposit beside the still-carrying one must not name the deposit
        // either — one carrying refusal keeps the typed wording. The
        // empty-handed worker takes the lower id, so after `apply_gather`
        // sorts the batch it is checked first: the deposit-full scan must
        // read every refused worker, not just the first.
        let cell = deposit_cell(4);
        for (index, slot) in Footprint::new(cell, 1, 1)
            .perimeter_cells()
            .into_iter()
            .enumerate()
        {
            spawn_idle_worker(&mut world, 14 + index as u32, &map, slot);
        }
        spawn_idle_worker(&mut world, 13, &map, GridPos::new(10, 9));
        let (message, code) = gather_feedback(&mut world, vec![22, 13], 4);
        assert_eq!(message, "Can't do that: too many workers on that job");
        assert_eq!(code, Some(RejectReason::Crowded));
        assert!(!message.contains("deposit"));
    }

    #[test]
    fn placement_result_stays_attributed_when_later_feedback_overwrites_latest() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        world.insert_resource(PendingCommands::default());
        world.insert_resource(PlacementCommandResults::default());
        world.insert_resource(CommandFeedback::default());
        world.resource_mut::<PendingCommands>().0.extend([
            PendingCommand {
                command: PlayerCommand::PlaceBuilding {
                    issuer: TeamId(1),
                    kind: BuildingKind::Wall,
                    anchor: GridPos::new(-1, -1),
                },
                placement_request_id: Some(71),
            },
            PendingCommand {
                command: PlayerCommand::Units(UnitCommand {
                    issuer: TeamId(1),
                    units: vec![UnitId(1)],
                    kind: UnitCommandKind::Stop,
                }),
                placement_request_id: None,
            },
        ]);

        apply_pending_commands(&mut world);

        let placement = world
            .resource_mut::<PlacementCommandResults>()
            .0
            .remove(&71)
            .expect("tracked placement result is retained");
        assert!(!placement.accepted);
        assert_eq!(
            placement.message.to_string(),
            "Can't build there: that's outside the map"
        );
        assert_eq!(
            world.resource::<CommandFeedback>().message.to_string(),
            "Command accepted for 1 unit(s)",
            "the unrelated later result remains the shared latest feedback"
        );
    }

    /// The full survival-fixture contract after setup/reset: seeded ids,
    /// indexes, stockpiles, a Start session, and no combat transients.
    fn assert_fixture_restored(world: &World) {
        let mut unit_ids: Vec<u32> = world
            .resource::<UnitIndex>()
            .iter()
            .map(|(id, _)| id.0)
            .collect();
        unit_ids.sort_unstable();
        assert_eq!(unit_ids, (1..=4).collect::<Vec<u32>>());

        let mut building_ids: Vec<u32> = world
            .resource::<BuildingIndex>()
            .iter()
            .map(|(id, _)| id.0)
            .collect();
        building_ids.sort_unstable();
        assert_eq!(
            building_ids,
            (1..=survival_building_count() as u32).collect::<Vec<u32>>()
        );

        assert_eq!(
            world.resource::<ResourceIndex>().iter().count(),
            RESOURCES.len(),
            "the seeded index covers the whole RESOURCES table"
        );
        assert_eq!(world.resource::<TeamEconomy>().0.len(), 1);
        let stockpile = &world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
        assert_eq!(
            (
                stockpile.food,
                stockpile.scrap,
                stockpile.coal,
                stockpile.crystals
            ),
            (200, 300, 150, 0)
        );
        assert_eq!(*world.resource::<WaveState>(), WaveState::default());
        assert!(matches!(
            world.resource::<MatchSession>().phase,
            MatchPhase::Start
        ));
        assert!(world.get_resource::<CombatEvents>().is_none());
        assert!(world.get_resource::<StagedCombatEvents>().is_none());
    }

    #[test]
    fn reset_and_restart_cycles_restore_the_fixture_once() {
        let mut world = World::new();
        setup_fixture(&mut world);
        assert_fixture_restored(&world);

        // Churn the running match: start, displace a unit, drain the
        // stockpile, settle a Result, and leave combat transients behind.
        start_match(&mut world);
        assert_eq!(world.resource::<MatchSession>().phase, MatchPhase::Playing);
        let unit = world.resource::<UnitIndex>().entity(UnitId(3)).unwrap();
        world
            .entity_mut(unit)
            .insert(SimPosition::new(Vec2::new(60.0, 60.0)));
        if let Some(mut economy) = world.get_resource_mut::<TeamEconomy>()
            && let Some(state) = economy.0.get_mut(&TeamId(1))
        {
            state.stockpile.food = 9999;
        }
        if let Some(mut session) = world.get_resource_mut::<MatchSession>() {
            session.phase = MatchPhase::Result(MatchResult(TeamId(2)));
        }
        world.insert_resource(CombatEvents(vec![CombatEvent {
            attacker: CombatTarget::Unit(UnitId(1)),
            target: CombatTarget::Unit(UnitId(2)),
            damage: 1,
            position: Vec2::ZERO,
            ranged: false,
            killed: false,
        }]));
        world.insert_resource(StagedCombatEvents(vec![CombatEvent {
            attacker: CombatTarget::Unit(UnitId(3)),
            target: CombatTarget::Unit(UnitId(4)),
            damage: 1,
            position: Vec2::ZERO,
            ranged: false,
            killed: false,
        }]));
        // Banked underground progress — an opened level, a placed room and
        // an active dig — must die with the match like heat and research.
        world.insert_resource(Underground {
            levels: vec![UndergroundLevel {
                slots: [Some(Room::new(RoomKind::Shelter)), None, None, None],
            }],
            excavation: Some(Excavation {
                elapsed_seconds: 9.0,
            }),
        });

        // Restart rides the reset seam; repeated cycles restore the initial
        // resources/entities/indexes exactly once, with no stale state.
        reset_fixture_world(&mut world);
        assert_fixture_restored(&world);
        assert_eq!(
            *world.resource::<Underground>(),
            Underground::default(),
            "restart reseeds an empty underground"
        );
        reset_fixture_world(&mut world);
        assert_fixture_restored(&world);
    }

    /// Restart wipes everything a used match banked: pending human commands
    /// and explored fog.
    #[test]
    fn restart_clears_pending_commands_and_used_fog() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);

        // A queued human command that never reached a fixed tick. The raw
        // test world has no app plugin, so insert the channel first.
        world.insert_resource(PendingCommands::default());
        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::Units(UnitCommand {
                    issuer: TeamId(1),
                    units: vec![UnitId(1)],
                    kind: UnitCommandKind::Move {
                        target: Vec2::new(60.5, 60.5),
                    },
                }),
                placement_request_id: None,
            });

        // Use the fog: a scout reveals a live alien at an authored entry.
        let fixture = MapFixture::battlefield();
        let map = fixture.map;
        let alien_cell = EntryZone::East.anchor();
        spawn_unit(
            &mut world,
            UnitId(5),
            TeamId(2),
            map.cell_center(alien_cell),
            UnitKind::Swarmer,
            unit_spec(UnitKind::Swarmer).speed,
        );
        let scout = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
        world
            .entity_mut(scout)
            .insert(SimPosition::new(map.cell_center(alien_cell)));
        refresh_visibility(&mut world, &map);
        assert!(explored_by(&world, TeamId(1), alien_cell));

        reset_fixture_world(&mut world);

        assert!(
            world.resource::<PendingCommands>().0.is_empty(),
            "restart must clear pending human commands"
        );
        assert!(matches!(
            world.resource::<MatchSession>().phase,
            MatchPhase::Start
        ));
        let map = world.resource::<GridMap>();
        let states = world.resource::<VisibilityMap>().packed_cell_states(
            TeamId(1),
            map.width(),
            map.height(),
        );
        let width = map.width();
        let alien_entry = EntryZone::East.anchor();
        assert_eq!(
            states[(alien_entry.y * width + alien_entry.x) as usize],
            0,
            "restart must return used fog to the entry's boot Unexplored state"
        );
    }

    /// The benchmark contract: the shared normal seed (fogged human core)
    /// extended with the director workload, and no
    /// `MatchSession` — the missing session reads as Playing forever, so a
    /// settled stale session cannot leak in and the load can never freeze.
    #[test]
    fn benchmark_reset_is_session_free_survival_workload() {
        let mut world = World::new();
        // A stale normal-skirmish session must not leak into the benchmark:
        // reset removes it, and the missing session reads as Playing.
        world.insert_resource(MatchSession {
            phase: MatchPhase::Result(MatchResult(TeamId(1))),
        });
        // Banked underground progress must not leak into the benchmark
        // either: the shared clear+reseed path restores the empty default.
        world.insert_resource(Underground {
            levels: vec![UndergroundLevel::default()],
            excavation: Some(Excavation {
                elapsed_seconds: 1.0,
            }),
        });
        reset_benchmark_world(&mut world);
        // The benchmark extension keeps the authored layout the snapshot
        // payload describes — asserted here so the metadata contract test
        // never has to launch a second full benchmark world.
        assert_layout_entries_agree(&world, "benchmark");
        assert!(world.get_resource::<MatchSession>().is_none());
        assert_eq!(*world.resource::<Underground>(), Underground::default());
        assert_eq!(
            active_phase(&world),
            MatchPhase::Playing,
            "the missing session reads as Playing"
        );

        // The one-base survival roster: four workers, 46 defenders, and
        // 150 actual aliens.
        let count =
            |team: TeamId, kind: UnitKind| sorted_unit_ids(&world, team, |u| u.kind == kind).len();
        assert_eq!(count(TeamId(1), UnitKind::Worker), 4);
        assert_eq!(count(TeamId(1), UnitKind::Guard), 23);
        assert_eq!(count(TeamId(1), UnitKind::Rifleman), 23);
        let aliens = [
            UnitKind::Swarmer,
            UnitKind::Spitter,
            UnitKind::Brute,
            UnitKind::Behemoth,
        ]
        .into_iter()
        .map(|kind| count(TeamId(2), kind))
        .sum::<usize>();
        assert_eq!(aliens, 150);
        assert_eq!(world.resource::<UnitIndex>().iter().count(), 200);
        assert_eq!(world.resource::<WaveState>().next_wave, 101);

        // One Research Center and every authored RESOURCES-table source
        // survive from the shared seed.
        let research_centers = world
            .resource::<BuildingIndex>()
            .iter()
            .filter(|(_, entity)| {
                world.get::<Building>(**entity).is_some_and(|building| {
                    building.kind == BuildingKind::ResearchCenter && building.construction.complete
                })
            })
            .count();
        assert_eq!(research_centers, 1);
        assert_eq!(
            world.resource::<ResourceIndex>().iter().count(),
            RESOURCES.len()
        );
        assert_eq!(
            world.resource::<BuildingIndex>().iter().count(),
            benchmark_building_count()
        );
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.coal,
            400
        );
        assert_eq!(world.resource::<IdAllocator>().next_building, 147);
    }

    /// Survival → benchmark → survival through the bridge reset seam:
    /// each leg reseeds clean indexes and fog with no residual buildings
    /// from the previous leg.
    #[test]
    fn survival_benchmark_survival_resets_leave_no_residual_buildings() {
        fn fog_is_fresh(world: &World) {
            let map = world.resource::<GridMap>();
            let states = world.resource::<VisibilityMap>().packed_cell_states(
                TeamId(1),
                map.width(),
                map.height(),
            );
            let width = map.width();
            let rc = MapFixture::team_starts()[0].research_center_anchor;
            assert_eq!(states[(rc.y * width + rc.x) as usize], 2);
            let entry = EntryZone::North.anchor();
            assert_eq!(states[(entry.y * width + entry.x) as usize], 0);
        }

        let mut world = World::new();
        setup_fixture(&mut world);
        assert_fixture_restored(&world);
        fog_is_fresh(&world);

        reset_benchmark_world(&mut world);
        assert!(world.get_resource::<MatchSession>().is_none());
        let mut teams = [0usize, 0usize];
        for (_, entity) in world.resource::<UnitIndex>().iter() {
            let unit = world.get::<Unit>(*entity).unwrap();
            teams[(unit.team.0 - 1) as usize] += 1;
        }
        assert_eq!(teams, [50, 150]);
        assert_eq!(
            world.resource::<BuildingIndex>().iter().count(),
            benchmark_building_count()
        );
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile.coal,
            400
        );
        assert_eq!(world.resource::<IdAllocator>().next_building, 147);
        fog_is_fresh(&world);

        reset_fixture_world(&mut world);
        assert_fixture_restored(&world);
        assert_eq!(world.resource::<IdAllocator>().next_building, 398);
        fog_is_fresh(&world);
    }

    /// Boundary contract for the actual `map_layout_snapshot` payload —
    /// the five entries `GrusBridgeNode::map_layout_snapshot` serializes
    /// into its dictionary via `map_layout_snapshot_entries`: exactly the
    /// ruled keys, each with its Variant type (`Int`/`Float`) and Phase A
    /// value, answered before any seed exists, and agreeing with the live
    /// seeded map and fog pack on boot and restart alike. A missing,
    /// renamed, extra or mistyped entry fails here. The benchmark
    /// extension's agreement is asserted inside
    /// `benchmark_reset_is_session_free_survival_workload`, which already
    /// builds that world — the payload contract itself stays
    /// seed-path-agnostic and never launches a second benchmark seed.
    #[test]
    fn map_layout_snapshot_payload_is_the_exact_five_key_contract() {
        // Pre-seed: the payload is static fixture data — no world exists.
        assert_eq!(
            map_layout_snapshot_entries(),
            [
                ("width", LayoutScalar::Int(i64::from(MAP_WIDTH))),
                ("height", LayoutScalar::Int(i64::from(MAP_HEIGHT))),
                (
                    "research_center_x",
                    LayoutScalar::Float(f64::from(MAP_WIDTH) / 2.0)
                ),
                (
                    "research_center_y",
                    LayoutScalar::Float(f64::from(MAP_HEIGHT) / 2.0)
                ),
                (
                    "resource_count",
                    LayoutScalar::Int(i64::try_from(RESOURCES.len()).unwrap())
                ),
            ],
            "exactly the five ruled keys, typed and valued"
        );

        // Live agreement: the same payload describes the seeded world.
        let mut world = World::new();
        setup_fixture(&mut world);
        assert_layout_entries_agree(&world, "boot");
        reset_fixture_world(&mut world);
        assert_layout_entries_agree(&world, "restart");
    }

    /// Live-agreement proof for the `map_layout_snapshot` payload
    /// entries: the running `GridMap` dimensions, the packed fog
    /// payload's cell count, the seeded Research Center's footprint
    /// center, and the resource census all match the entries the
    /// dictionary serializes.
    fn assert_layout_entries_agree(world: &World, seed: &str) {
        let [
            (_, width),
            (_, height),
            (_, center_x),
            (_, center_y),
            (_, count),
        ] = map_layout_snapshot_entries();
        let map = world.resource::<GridMap>();
        assert_eq!(
            (width.int(), height.int()),
            (i64::from(map.width()), i64::from(map.height())),
            "{seed}: live map shape"
        );
        let states = world.resource::<VisibilityMap>().packed_cell_states(
            TeamId(1),
            map.width(),
            map.height(),
        );
        assert_eq!(
            states.len() as i64,
            width.int() * height.int(),
            "{seed}: fog pack covers the authored shape"
        );
        assert_eq!(
            world.resource::<ResourceIndex>().iter().count() as i64,
            count.int(),
            "{seed}: resource census"
        );
        let core = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .expect("the seeded Research Center");
        let center = world.get::<Footprint>(core).unwrap().center();
        assert_eq!(
            (f64::from(center.x), f64::from(center.y)),
            (center_x.float(), center_y.float()),
            "{seed}: core footprint center"
        );
    }

    /// The bridge drain is Team-1-only: a tick whose sim slot holds both a
    /// Team-1 and a Team-2 route reject surfaces only Team 1's code as human
    /// `CommandFeedback`, leaves Team 2's entry in the sim resource, and a
    /// second drain with no pending Team-1 reject publishes nothing new.
    #[test]
    fn route_reject_drain_surfaces_team_one_only() {
        let mut world = World::new();
        world.insert_resource(LastRouteReject(std::collections::HashMap::from([
            (TeamId(1), RejectReason::Unreachable),
            (TeamId(2), RejectReason::Crowded),
        ])));
        world.insert_resource(CommandFeedback::default());

        drain_route_reject_feedback(&mut world);

        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(feedback.revision, 1);
        assert_eq!(
            feedback.message.to_string(),
            "Worker can't get there: there's no route there"
        );
        assert_eq!(feedback.last_reject_code, Some(RejectReason::Unreachable));
        assert_eq!(
            world.resource::<LastRouteReject>().0.get(&TeamId(2)),
            Some(&RejectReason::Crowded),
            "the Team-2 entry stays in the sim resource"
        );
        assert!(
            !world
                .resource::<LastRouteReject>()
                .0
                .contains_key(&TeamId(1)),
            "the drained Team-1 entry is consumed"
        );

        // Nothing pending for Team 1: the feedback channel is untouched.
        let revision = world.resource::<CommandFeedback>().revision;
        drain_route_reject_feedback(&mut world);
        assert_eq!(world.resource::<CommandFeedback>().revision, revision);
        assert_eq!(
            world.resource::<LastRouteReject>().0.get(&TeamId(2)),
            Some(&RejectReason::Crowded),
            "a Team-2-only slot never publishes human feedback"
        );
    }

    /// The heat fields behind `economy_snapshot`: neutral 0/0 at full
    /// efficiency until the first scheduled heat step, then the seeded
    /// Research Center's 15/10 live totals.
    #[test]
    fn economy_snapshot_heat_fields_read_the_seeded_fixture() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);

        assert_eq!(
            heat_fields(&world),
            (0, 0, 1.0),
            "the default seed state reads neutral, never a fake deficit"
        );
        step_heat(&mut world, SIM_STEP_SECONDS);
        assert_eq!(
            heat_fields(&world),
            (15, 10, 1.0),
            "the first heat step publishes the warm Research Center totals"
        );
    }

    /// A world without `HeatState` (and an unstepped default) report 0/0 at
    /// the full fractional efficiency; a deficit reports its exact fraction
    /// and a severe one floors at `MIN_SURFACE_EFFICIENCY`.
    #[test]
    fn economy_snapshot_heat_fields_default_neutral_and_floor_deficits() {
        let mut world = World::new();
        assert_eq!(heat_fields(&world), (0, 0, 1.0));
        world.insert_resource(HeatState::default());
        assert_eq!(heat_fields(&world), (0, 0, 1.0));

        world.insert_resource(HeatState {
            supply: 15,
            demand: 16,
            burn_remainder: 0.0,
        });
        let (supply, demand, efficiency) = heat_fields(&world);
        assert_eq!((supply, demand), (15, 16));
        assert!(
            (efficiency - 0.9375).abs() < 1e-6,
            "15/16 must read as the exact fractional efficiency, got {efficiency}"
        );

        world.insert_resource(HeatState {
            supply: 1,
            demand: 16,
            burn_remainder: 0.0,
        });
        let (_, _, efficiency) = heat_fields(&world);
        assert!(
            (efficiency - grus_sim::MIN_SURFACE_EFFICIENCY).abs() < 1e-6,
            "a severe deficit floors at MIN_SURFACE_EFFICIENCY, got {efficiency}"
        );
    }

    /// The cold-state selection: only completed friendly buildings with
    /// catalogue heat demand tint while the live efficiency is below 1 —
    /// construction sites and zero-demand kinds (Wall, Furnace) and enemy
    /// structures never do.
    #[test]
    fn cold_state_selects_only_completed_friendly_heat_demanding_buildings() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);

        let seed_building =
            |world: &mut World, id: u32, team: TeamId, kind: BuildingKind, complete: bool| {
                let spec = building_spec(kind);
                world
                    .spawn((
                        Building {
                            id: BuildingId(id),
                            team,
                            kind,
                            construction: ConstructionState {
                                progress_seconds: 0.0,
                                complete,
                            },
                        },
                        Footprint::new(GridPos::new(60, 60), spec.width, spec.height),
                        Health {
                            current: spec.max_health,
                            max: spec.max_health,
                        },
                    ))
                    .id()
            };
        seed_building(&mut world, 51, TeamId(1), BuildingKind::Bunkhouse, false);
        seed_building(&mut world, 52, TeamId(1), BuildingKind::Wall, true);
        seed_building(&mut world, 53, TeamId(1), BuildingKind::CoalFurnace, true);
        seed_building(&mut world, 54, TeamId(2), BuildingKind::Depot, true);

        let rc_entity = world
            .resource::<BuildingIndex>()
            .entity(BuildingId(1))
            .unwrap();
        let (rc_team, rc_kind, rc_complete) = {
            let rc = world.get::<Building>(rc_entity).unwrap();
            (rc.team, rc.kind, rc.construction.complete)
        };
        assert_eq!(rc_team, TeamId(1));
        assert!(rc_complete);
        assert_eq!(building_spec(rc_kind).heat_demand, 10);

        // A warm world tints nothing, the Research Center included.
        assert!(!building_is_cold(&world, rc_team, rc_kind, rc_complete));

        // A live deficit tints only the completed friendly heat consumers.
        world.insert_resource(HeatState {
            supply: 15,
            demand: 16,
            burn_remainder: 0.0,
        });
        assert!(building_is_cold(&world, rc_team, rc_kind, rc_complete));
        assert!(
            !building_is_cold(&world, TeamId(1), BuildingKind::Bunkhouse, false),
            "construction sites never tint"
        );
        assert!(
            !building_is_cold(&world, TeamId(1), BuildingKind::Wall, true),
            "zero-demand Walls never tint"
        );
        assert!(
            !building_is_cold(&world, TeamId(1), BuildingKind::CoalFurnace, true),
            "zero-demand Furnaces never tint"
        );
        assert!(
            !building_is_cold(&world, TeamId(2), BuildingKind::Depot, true),
            "enemy buildings never tint"
        );
    }

    /// HPA-181: the appended CoalFurnace kind must round-trip the wire
    /// name — outbound serializer and inbound parser share `kind_name_str`.
    #[test]
    fn coal_furnace_catalogue_name_round_trips_the_parser() {
        let name = kind_name_str(BuildingKind::CoalFurnace);
        assert_eq!(name, "CoalFurnace");
        assert_eq!(
            parse_building_kind_str(&name),
            Some(BuildingKind::CoalFurnace)
        );
    }

    /// HPA-188: the appended advanced-tower kinds round-trip the same wire
    /// name contract — `kind_name_str` is the single spelling — while
    /// near-miss and spaced-out spellings reject at the bridge parser.
    #[test]
    fn advanced_tower_catalogue_names_round_trip_the_parser() {
        for kind in [BuildingKind::FlameTower, BuildingKind::CrystalLance] {
            let name = kind_name_str(kind);
            assert_eq!(
                parse_building_kind_str(&name),
                Some(kind),
                "{name} must parse"
            );
        }
        for foreign in [
            "Flame Turret",
            "flametower",
            "FlameTurret",
            "LaserTower",
            "CrystalTower",
            "Crystal Lance",
            "",
        ] {
            assert_eq!(
                parse_building_kind_str(foreign),
                None,
                "foreign name {foreign} must reject"
            );
        }
    }

    /// The per-kind `unlock_points` the catalogue serializes derives only
    /// from `BuildingSpec::research_unlock_percent` through the shared
    /// `research::unlock_points` helper — 25% of 35,000 for Flame Tower, 50%
    /// for Crystal Lance, 0 (always available) for every other kind. No
    /// bridge-side point table may drift from the sim's milestone rule.
    #[test]
    fn catalogue_unlock_points_derive_only_from_research_percents() {
        assert_eq!(
            building_spec(BuildingKind::FlameTower).research_unlock_percent,
            25
        );
        assert_eq!(
            building_spec(BuildingKind::CrystalLance).research_unlock_percent,
            50
        );
        for kind in BuildingKind::ALL {
            let expected = match kind {
                BuildingKind::FlameTower => RESEARCH_TARGET_POINTS * 25 / 100,
                BuildingKind::CrystalLance => RESEARCH_TARGET_POINTS * 50 / 100,
                _ => 0,
            };
            assert_eq!(
                unlock_points(building_spec(kind).research_unlock_percent),
                expected,
                "{kind:?} unlock_points must match the derived milestone"
            );
        }
    }

    /// The engine-free triple behind `research_snapshot`: a fresh fixture
    /// reads zero banked points at the full warm rate — ETA target / base
    /// rate — and a live heat deficit slows the rate and stretches the ETA by
    /// the same `surface_efficiency` the advancement step consumes, so HUD
    /// estimate and progression can never diverge.
    #[test]
    fn research_snapshot_fields_track_points_rate_and_live_eta() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        let target = f64::from(RESEARCH_TARGET_POINTS);

        // Exercise the missing-resource default for real: drop the
        // `ResearchState` the seed inserted so the read below is the
        // absent-resource path — zero banked points, the catalogue base
        // rate.
        world.remove_resource::<ResearchState>();
        let (points, rate, eta) = research_fields(&world);
        assert_eq!(points, 0.0);
        assert_eq!(rate, RESEARCH_BASE_PER_SECOND);
        assert_eq!(eta, target / RESEARCH_BASE_PER_SECOND);

        // Banked progress shortens the ETA by the same live rate the tick
        // advances.
        add_research(&mut world, 100.0);
        let (points, rate, eta) = research_fields(&world);
        assert_eq!(points, 100.0);
        assert_eq!(rate, RESEARCH_BASE_PER_SECOND);
        assert_eq!(eta, (target - 100.0) / RESEARCH_BASE_PER_SECOND);

        // A 15/16 heat deficit scales the rate and the ETA identically.
        world.insert_resource(HeatState {
            supply: 15,
            demand: 16,
            burn_remainder: 0.0,
        });
        let (_, rate, eta) = research_fields(&world);
        let expected_rate = RESEARCH_BASE_PER_SECOND * f64::from(15.0_f32 / 16.0);
        assert!(
            (rate - expected_rate).abs() < 1e-9,
            "cold surface must scale the reported rate, got {rate}"
        );
        assert!(
            (eta - (target - 100.0) / expected_rate).abs() < 1e-9,
            "the ETA must stretch with the same rate, got {eta}"
        );
    }

    /// Every session phase keeps the read-only snapshot numeric and
    /// stable — frozen progress still reports banked points and the
    /// would-be rate — and reaching the target reports an ETA of exactly
    /// zero.
    #[test]
    fn research_snapshot_fields_stay_numeric_across_phases_and_zero_at_target() {
        let mut world = World::new();
        let target = f64::from(RESEARCH_TARGET_POINTS);
        for phase in [
            MatchPhase::Start,
            MatchPhase::Paused,
            MatchPhase::Result(MatchResult(TeamId(2))),
        ] {
            world.insert_resource(MatchSession { phase });
            let (points, rate, eta) = research_fields(&world);
            assert!(
                points == 0.0 && rate > 0.0 && eta == target / RESEARCH_BASE_PER_SECOND,
                "{phase:?} must still read numeric/stable fields, got ({points}, {rate}, {eta})"
            );
        }

        world.insert_resource(MatchSession {
            phase: MatchPhase::Playing,
        });
        add_research(&mut world, target);
        let (points, _, eta) = research_fields(&world);
        assert_eq!(points, target);
        assert_eq!(eta, 0.0, "a finished match reports ETA 0");
    }

    /// The one ETA rule: completed progress is checked before the rate —
    /// `0` exactly at the target — then `remaining / rate`. The catalogue
    /// 25% efficiency floor keeps the live rate positive, so the floored
    /// cold rate is the slowest case the HUD can ever show.
    #[test]
    fn research_eta_reports_zero_at_target_and_divides_by_the_rate() {
        assert_eq!(research_eta(4_500.0, 2.0), 2_250.0);
        assert_eq!(research_eta(0.0, 2.0), 0.0);
        assert_eq!(research_eta(0.0, 0.0), 0.0);
        assert_eq!(research_eta(8_900.0, 0.5), 17_800.0);
    }

    /// The command path the Analyze button drives: a queued
    /// `PlayerCommand::Analyze` reaches the shared dispatcher on the next
    /// fixed tick and reports the sim's typed reject — the zero-Crystal
    /// fixture's `InsufficientResources` — through the normal
    /// `CommandFeedback` channel, spending nothing and banking no points.
    #[test]
    fn analyze_dispatch_reports_the_sim_typed_reject() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        world.insert_resource(PendingCommands::default());
        world.insert_resource(CommandFeedback::default());
        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::Analyze {
                    issuer: TeamId(1),
                    building: BuildingId(1),
                },
                placement_request_id: None,
            });

        apply_pending_commands(&mut world);

        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(
            feedback.message.to_string(),
            "Can't do that: not enough resources"
        );
        assert_eq!(
            feedback.last_reject_code,
            Some(RejectReason::InsufficientResources)
        );
        assert_eq!(
            research_points(&world),
            0.0,
            "a rejected Analyze banks no research"
        );
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .crystals,
            0,
            "a rejected Analyze spends nothing"
        );
    }

    #[test]
    fn queue_head_remaining_seconds_scales_by_surface_efficiency() {
        assert_eq!(queue_head_remaining_seconds(10.0, 0.0, 1.0), 10.0);
        assert_eq!(queue_head_remaining_seconds(10.0, 5.0, 0.5), 10.0);
        assert_eq!(queue_head_remaining_seconds(10.0, 0.0, 0.5), 20.0);
        assert_eq!(queue_head_remaining_seconds(10.0, 12.0, 0.5), 0.0);
        assert_eq!(queue_head_remaining_seconds(0.0, 0.0, 0.5), 0.0);
    }

    /// The construction ETA is ceil-ed wall-clock seconds at the capped
    /// arrived-builder rate, never negative, 0 once complete and -1 while
    /// no builder works or the phase is frozen.
    #[test]
    fn construction_remaining_seconds_ceils_caps_freeze_and_completes() {
        assert_eq!(construction_remaining_seconds(15, 0.0, 4, false, true), 4.0);
        assert_eq!(construction_remaining_seconds(15, 3.0, 4, false, true), 3.0);
        assert_eq!(
            construction_remaining_seconds(15, 2.9999983, 4, false, true),
            3.0,
            "fixed-tick accumulation error must not round an exact boundary up"
        );
        assert_eq!(
            construction_remaining_seconds(15, 0.0, 1, false, true),
            15.0
        );
        assert_eq!(
            construction_remaining_seconds(15, 10.0, 2, false, true),
            3.0
        );
        assert_eq!(
            construction_remaining_seconds(15, 0.0, 0, false, true),
            -1.0
        );
        assert_eq!(
            construction_remaining_seconds(15, 0.0, 4, false, false),
            -1.0
        );
        assert_eq!(construction_remaining_seconds(15, 15.0, 4, true, true), 0.0);
        assert_eq!(
            construction_remaining_seconds(15, 15.0, 4, true, false),
            0.0
        );
        assert_eq!(
            construction_remaining_seconds(15, 0.0, 8, false, true),
            4.0,
            "the working count is capped at MAX_BUILDERS_PER_SITE: 15/8 would be 2"
        );
    }

    #[test]
    fn build_room_parser_preserves_wire_indices_and_rejects_invalid_arguments() {
        assert_eq!(
            parse_build_room_command(3, 0, "Lab"),
            Some(PlayerCommand::BuildRoom {
                issuer: TeamId(1),
                level: 3,
                slot: 0,
                kind: RoomKind::Lab,
            })
        );
        assert!(parse_build_room_command(i32::MAX, 3, "Shelter").is_some());
        for (level, slot, kind) in [
            (-1, 0, "Shelter"),
            (1, -1, "Shelter"),
            (1, 256, "Shelter"),
            (1, i32::MAX, "Shelter"),
            (1, 0, "shelter"),
            (1, 0, ""),
        ] {
            assert_eq!(parse_build_room_command(level, slot, kind), None);
        }
        // Representable but invalid sim indices still reach authoritative
        // validation and its normal OutOfBounds command feedback.
        assert!(parse_build_room_command(0, 4, "Shelter").is_some());
    }

    #[test]
    fn clear_gameplay_world_removes_underground_before_any_reseed() {
        let mut world = World::new();
        setup_fixture(&mut world);
        world
            .resource_mut::<Underground>()
            .levels
            .push(UndergroundLevel::default());
        clear_gameplay_world(&mut world);
        assert!(world.get_resource::<Underground>().is_none());
        let view = underground_view(&world);
        assert_eq!(view.depth, 0);
        assert!(!view.excavating);
        assert!(view.levels.is_empty());
    }

    /// HPA-288 room wire names round-trip exactly like building/unit names —
    /// `kind_name_str` is the one spelling both directions share — while
    /// near-miss, foreign and empty spellings reject at the bridge parser
    /// before anything is queued.
    #[test]
    fn room_kind_parser_accepts_exactly_the_catalogue_names() {
        for (name, kind) in [
            ("Shelter", RoomKind::Shelter),
            ("Greenhouse", RoomKind::Greenhouse),
            ("CoalVein", RoomKind::CoalVein),
            ("GeothermalTap", RoomKind::GeothermalTap),
            ("Lab", RoomKind::Lab),
            ("DeepMine", RoomKind::DeepMine),
        ] {
            assert_eq!(parse_room_kind_str(name), Some(kind));
            assert_eq!(kind_name_str(kind), name);
        }
        for foreign in [
            "Shelter ",
            "shelter",
            "Green House",
            "Geothermal Tap",
            "Bunkhouse",
            "DeepMine ",
            "",
        ] {
            assert_eq!(
                parse_room_kind_str(foreign),
                None,
                "foreign name {foreign} must reject"
            );
        }
    }

    /// Every room kind's shown output straight off the catalogue row, with
    /// the geothermal depth bonus at the level asked for.
    #[test]
    fn room_effect_reports_each_catalogue_output() {
        for (kind, level, name, amount) in [
            (RoomKind::Shelter, 1, "Population", 10.0),
            (RoomKind::Greenhouse, 1, "Food", 0.5),
            (RoomKind::CoalVein, 2, "Coal", 0.4),
            (RoomKind::DeepMine, 4, "Scrap", 0.4),
            (RoomKind::Lab, 3, "Research", 1.35),
            (RoomKind::GeothermalTap, 3, "Heat", 15.0),
            (RoomKind::GeothermalTap, 4, "Heat", 20.0),
            (RoomKind::GeothermalTap, 7, "Heat", 35.0),
            // The shared saturating helper: an absurd depth saturates
            // instead of panicking or wrapping.
            (
                RoomKind::GeothermalTap,
                u32::MAX,
                "Heat",
                f64::from(u32::MAX),
            ),
        ] {
            assert_eq!(
                room_effect(&room_spec(kind), level),
                Some((name.to_string(), amount)),
                "{kind:?} at L{level}"
            );
        }
    }

    /// A slot reports its output at its own level, while still building too.
    #[test]
    fn underground_view_reads_tap_heat_at_each_slot_level() {
        let mut underground = Underground::default();
        underground.levels.resize_with(7, UndergroundLevel::default);
        for level in [3, 4, 7] {
            underground.levels[level - 1].slots[0] = Some(Room::new(RoomKind::GeothermalTap));
        }
        let mut world = World::new();
        world.insert_resource(underground);

        let view = underground_view(&world);

        for (level, heat) in [(3, 15.0), (4, 20.0), (7, 35.0)] {
            let tap = &view.levels[level - 1].slots[0];
            assert!(!tap.complete);
            assert_eq!(tap.output, Some(("Heat".to_string(), heat)), "L{level}");
        }
    }

    /// The engine-free read behind `underground_snapshot` before any
    /// fixture (safe default) and on the fresh fixture: depth 0, no dig,
    /// and the Rust-computed L1 price/duration the panel renders verbatim.
    #[test]
    fn underground_view_reads_the_seeded_fixture_as_depth_zero() {
        let empty = underground_view(&World::new());
        assert_eq!(empty.depth, 0);
        assert_eq!((empty.next_cost.scrap, empty.next_cost.coal), (100, 50));
        assert_eq!(empty.next_seconds, 30);

        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);

        let view = underground_view(&world);
        assert_eq!(view.depth, 0);
        assert!(!view.excavating);
        assert_eq!(view.target, 1);
        assert_eq!(view.progress, 0.0);
        assert_eq!(view.remaining, 30.0);
        assert_eq!(
            (
                view.next_cost.scrap,
                view.next_cost.coal,
                view.next_cost.food,
                view.next_cost.crystals
            ),
            (100, 50, 0, 0)
        );
        assert_eq!(view.next_seconds, 30);
        assert!(view.levels.is_empty());
    }

    /// The read mid-journey: an active dig reports target/progress/
    /// remaining against its own catalogue duration, building and complete
    /// rooms both report their output, and an empty slot reports neither kind
    /// nor output.
    #[test]
    fn underground_view_tracks_dig_and_room_progress() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);
        let mut building = Room::new(RoomKind::Shelter);
        building.progress_seconds = 7.5;
        let mut complete = Room::new(RoomKind::Lab);
        complete.progress_seconds = 30.0;
        world.insert_resource(Underground {
            levels: vec![
                UndergroundLevel {
                    slots: [Some(building), None, None, None],
                },
                UndergroundLevel::default(),
                UndergroundLevel {
                    slots: [None, None, None, Some(complete)],
                },
            ],
            excavation: Some(Excavation {
                elapsed_seconds: 12.0,
            }),
        });

        let view = underground_view(&world);
        assert_eq!(view.depth, 3);
        assert!(view.excavating);
        assert_eq!(view.target, 4);
        assert!(
            (view.progress - 12.0 / 75.0).abs() < 1e-6,
            "L4 digs for 75s, got {}",
            view.progress
        );
        assert!((view.remaining - 63.0).abs() < 1e-6);
        // next_cost/time describe the dig at `target` — the active one here.
        assert_eq!((view.next_cost.scrap, view.next_cost.coal), (410, 205));
        assert_eq!(view.next_seconds, 75);
        assert_eq!(
            view.levels.iter().map(|row| row.level).collect::<Vec<_>>(),
            [1, 2, 3]
        );
        assert!(view.levels.iter().all(|row| row.slots.len() == 4));

        let level = &view.levels[0];
        assert_eq!(level.level, 1);
        assert_eq!(level.slots.len(), ROOM_SLOTS_PER_LEVEL);
        let shelter = &level.slots[0];
        assert_eq!(shelter.kind, Some(RoomKind::Shelter));
        assert!(!shelter.complete);
        assert!((shelter.progress - 0.5).abs() < 1e-6);
        assert!((shelter.remaining - 7.5).abs() < 1e-6);
        assert_eq!(shelter.output, Some(("Population".to_string(), 10.0)));
        let lab = &view.levels[2].slots[3];
        assert!(lab.complete);
        assert_eq!(lab.progress, 1.0);
        assert_eq!(lab.remaining, 0.0);
        assert_eq!(lab.output, Some(("Research".to_string(), 1.35)));
        assert_eq!(level.slots[1].kind, None);
        assert_eq!(level.slots[1].output, None);
        assert_eq!(level.slots[2].kind, None);
        assert_eq!(level.slots[3].kind, None);

        let before = world.resource::<Underground>().clone();
        world.insert_resource(MatchSession {
            phase: MatchPhase::Paused,
        });
        assert_eq!(
            underground_view(&world),
            view,
            "paused inspection keeps the same read"
        );
        assert_eq!(
            *world.resource::<Underground>(),
            before,
            "snapshots are read-only"
        );
    }

    /// A depth no `u32` stockpile could ever pay still reports a plain
    /// saturated price and duration — never a wrapped-cheap dig and never
    /// an "unavailable" branch the UI would need.
    #[test]
    fn underground_view_reports_a_plain_saturated_price_past_representable_depth() {
        let fixture = MapFixture::battlefield();
        let mut map = fixture.map.clone();
        let mut world = World::new();
        seed_skirmish(&mut world, &mut map, &fixture);

        // Pin the representable boundary itself, then read past it.
        let (representable, _) = excavation_cost_and_seconds(38);
        assert_eq!(representable.scrap, 3_568_119_232);
        let mut deep = Underground::default();
        deep.levels.resize_with(38, UndergroundLevel::default);
        world.insert_resource(deep);
        let view = underground_view(&world);
        assert_eq!(view.depth, 38);
        assert_eq!(view.target, 39);
        assert_eq!(
            view.next_cost.scrap,
            u32::MAX,
            "the price saturates, never wraps"
        );
        assert_eq!(view.next_cost.coal, u32::MAX.div_ceil(2));
        assert_eq!(view.next_seconds, 30 + 15 * 38);
        assert!(!view.excavating);
        assert!((view.remaining - 600.0).abs() < 1e-6);
    }

    /// The queued-command path the panel buttons drive: an accepted
    /// Excavate starts the single dig and spends exactly the catalogue L1
    /// price, and a BuildRoom against a level the dig has not opened yet
    /// surfaces its typed reject through the shared feedback channel — no
    /// separate underground error path exists.
    #[test]
    fn excavate_and_build_room_dispatch_through_the_shared_queue() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        world.insert_resource(PendingCommands::default());
        world.insert_resource(CommandFeedback::default());
        world.resource_mut::<PendingCommands>().0.extend([
            PendingCommand {
                command: PlayerCommand::Excavate { issuer: TeamId(1) },
                placement_request_id: None,
            },
            PendingCommand {
                command: PlayerCommand::BuildRoom {
                    issuer: TeamId(1),
                    level: 1,
                    slot: 0,
                    kind: RoomKind::Shelter,
                },
                placement_request_id: None,
            },
        ]);

        apply_pending_commands(&mut world);

        // The later BuildRoom reject is the shared latest line — the level
        // the dig is still opening is simply missing (`OutOfBounds`).
        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(
            feedback.message.to_string(),
            "Can't do that: that's outside the map"
        );
        assert_eq!(feedback.last_reject_code, Some(RejectReason::OutOfBounds));
        assert_eq!(feedback.revision, 1);
        let underground = world.resource::<Underground>();
        assert!(underground.excavation.is_some(), "the accepted dig started");
        assert_eq!(underground.depth(), 0, "the dig has opened no level yet");
        let stockpile = &world.resource::<TeamEconomy>().0[&TeamId(1)].stockpile;
        assert_eq!(
            (stockpile.scrap, stockpile.coal),
            (200, 100),
            "exactly the L1 price left the ledger"
        );
    }

    /// The snapshot read is exact at all four steps for both kinds: the
    /// numbers below pin the spec table (never re-derived in the test),
    /// and the last step offers nothing — zero cost, no `next` health.
    #[test]
    fn reinforcement_view_reads_every_step_for_both_kinds() {
        let mut world = World::new();
        for (step, scrap, wall_now, wall_next, gate_now, gate_next) in [
            (0, 1_500, 2_400, Some(3_600), 600, Some(900)),
            (1, 3_000, 3_600, Some(4_800), 900, Some(1_200)),
            (2, 5_000, 4_800, Some(7_200), 1_200, Some(1_800)),
        ] {
            world.insert_resource(Reinforcement { step });
            let view = reinforcement_view(&world);
            assert_eq!((view.level, view.max_level), (step, 3));
            assert_eq!(view.cost.unwrap().scrap, scrap);
            assert_eq!((view.wall_now, view.wall_next), (wall_now, wall_next));
            assert_eq!((view.gate_now, view.gate_next), (gate_now, gate_next));
        }

        world.insert_resource(Reinforcement { step: 3 });
        let view = reinforcement_view(&world);
        assert_eq!(view.level, 3);
        assert_eq!(view.cost, None, "the last step offers nothing");
        assert_eq!(view.wall_now, 7_200);
        assert_eq!(view.wall_next, None);
        assert_eq!(view.gate_now, 1_800);
        assert_eq!(view.gate_next, None);
    }

    /// The queued-command path the Defense button drives: with the seeded
    /// 300 Scrap topped up, an accepted Reinforce banks exactly one step
    /// and debits exactly the step-1 price, and reports through the shared
    /// feedback channel as a clean bare accept.
    #[test]
    fn reinforce_dispatch_through_the_shared_queue_buys_one_step() {
        let mut world = World::new();
        setup_fixture(&mut world);
        start_match(&mut world);
        if let Some(mut economy) = world.get_resource_mut::<TeamEconomy>()
            && let Some(state) = economy.0.get_mut(&TeamId(1))
        {
            state.stockpile.scrap = 2_000;
        }
        world.insert_resource(PendingCommands::default());
        world.insert_resource(CommandFeedback::default());
        world
            .resource_mut::<PendingCommands>()
            .0
            .push(PendingCommand {
                command: PlayerCommand::Reinforce { issuer: TeamId(1) },
                placement_request_id: None,
            });

        apply_pending_commands(&mut world);

        let feedback = world.resource::<CommandFeedback>();
        assert_eq!(feedback.message.to_string(), "Command accepted");
        assert_eq!(feedback.last_reject_code, None);
        assert_eq!(feedback.revision, 1);
        assert_eq!(reinforcement_step(&world), 1);
        assert_eq!(
            world.resource::<TeamEconomy>().0[&TeamId(1)]
                .stockpile
                .scrap,
            500,
            "exactly the step-1 price left the ledger"
        );
    }

    /// A bought step is match state: the fixture reset (restart path) and
    /// the benchmark reset both return the city to step 0 — the seed's
    /// inverse removes the resource with the rest of the match.
    #[test]
    fn both_resets_return_a_bought_step_to_zero() {
        let mut world = World::new();
        setup_fixture(&mut world);
        world.insert_resource(Reinforcement { step: 2 });

        reset_fixture_world(&mut world);
        assert_eq!(reinforcement_step(&world), 0);

        world.insert_resource(Reinforcement { step: 3 });
        reset_benchmark_world(&mut world);
        assert_eq!(reinforcement_step(&world), 0);
    }
}
