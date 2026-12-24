//! Canonical fixed-step order: `step_tick` runs waves → underground →
//! heat → combat → movement → economy → construction → production →
//! research → visibility, and these tests call that one function. Aliens
//! enter combat in their spawn tick, a room completing in the underground
//! step reaches this same tick's heat supply and research rate, heat
//! computed in the tick scales its combat/production/research consumers,
//! movement arrival is visible to economy/construction in the same tick,
//! construction completion feeds production, a lethal hit on the core
//! settles Defeat before the same tick's research gain — Lab-boosted or
//! not — and rallied production moves next.

use std::cell::RefCell;
use std::collections::{HashSet, VecDeque};

use bevy::math::Vec2;
use bevy::prelude::{Entity, World};
use grus_sim::catalog::{ANALYZE_COST, building_spec, unit_spec};
use grus_sim::{
    AttackCooldown, Building, BuildingId, BuildingIndex, BuildingKind, Carry, CombatEvents,
    CombatOrder, CombatTarget, ConstructionState, Dropoff, EntryZone, Footprint, GatherProgress,
    GridMap, GridPos, Health, HeatState, LostGates, MIN_SURFACE_EFFICIENCY, MapFixture, MatchPhase,
    MatchResult, MatchSession, MoveOrder, PlayerCommand, ProductionJob, ProductionKind,
    ProductionQueue, RESEARCH_BASE_PER_SECOND, RESEARCH_TARGET_POINTS,
    RESEARCH_WAVE_BOOST_DENOMINATOR, RESEARCH_WAVE_BOOST_NUMERATOR, RESEARCH_WAVE_BOOST_PERCENT,
    RESOURCES, ResearchState, ResourceId, ResourceKind, Room, RoomKind, SIM_STEP_SECONDS,
    SimPosition, TeamEconomy, TeamId, Underground, UndergroundLevel, Unit, UnitCommand,
    UnitCommandKind, UnitId, UnitIndex, UnitKind, VisibilityMap, WaveState, WorkerTask,
    apply_player_command, explored_by, live_alien_ids, plan_roster, population_used,
    refresh_visibility, research_rate, room_spec, seed_skirmish, seed_survival, spawn_unit,
    starting_city_area, step_combat, step_construction, step_production, step_tick, step_waves,
    unlock_points, visible_to, wave_budget,
};

const TEAM: TeamId = TeamId(1);
/// Authored team-1 Research Center and ration cache.
const RESEARCH_CENTER: BuildingId = BuildingId(1);
const RATIONS: ResourceId = ResourceId(1);
/// The placed Barracks takes the first runtime building id after the seeded
/// human Research Center.
const BARRACKS: BuildingId = BuildingId(2);

/// Production runs after movement, economy and construction: in the tick a
/// queued unit completes, a worker's gather arrival transitions to
/// `Gathering`, a builder's arrival transitions to `Constructing` and the
/// spawn exists — but the rallied spawn has not moved yet, because movement
/// already ran. It starts marching on the next tick.
#[test]
fn production_completion_spawns_after_movement_so_the_rallied_unit_marches_next_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);

    // Gatherer A parks beside the authored safe ration cache; worker 2 stays
    // home as the builder for the authored Barracks slot.
    let rations_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == RATIONS)
        .expect("the authored ration cache")
        .cell;
    let gatherer = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(gatherer).insert(SimPosition::new(
        map.cell_center(GridPos::new(rations_cell.x - 1, rations_cell.y)),
    ));
    let builder = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();

    // A Research Center rally point on open ground south-east of the
    // footprint: the spawn must march to it, but only after its completion
    // tick. The offset keeps it on open ground if the authored anchor moves.
    let core_anchor = MapFixture::team_starts()[0].research_center_anchor;
    let rally = GridPos::new(core_anchor.x + 8, core_anchor.y + 12);

    // Commands queued ahead of the chain; the helper drains whatever is
    // queued through the public dispatcher before each tick's systems run.
    let queue: RefCell<Vec<PlayerCommand>> = RefCell::new(vec![
        PlayerCommand::SetRally {
            issuer: TEAM,
            building: RESEARCH_CENTER,
            target: rally,
        },
        PlayerCommand::EnqueueUnit {
            issuer: TEAM,
            building: RESEARCH_CENTER,
            kind: UnitKind::Worker,
        },
    ]);
    let apply_queued_test_commands = |world: &mut World, map: &mut GridMap| {
        for command in queue.borrow_mut().drain(..) {
            let outcome = apply_player_command(world, map, command);
            assert_eq!(outcome.reject, None, "queued command rejected: {outcome:?}");
        }
    };

    // Tick arithmetic (0.3 cells per movement tick at worker speed):
    // - The Worker job enqueued at tick 1 completes at tick 300 (15s /
    //   0.05).
    // - Barracks placed at tick 270: builder walks 6 cells over 24 movement
    //   ticks (271..=294) and arrives at tick 294.
    // - Gather tasked at tick 296: gatherer walks 1 cell over 4 movement
    //   ticks (297..=300) and arrives at tick 300.
    let place_barracks = PlayerCommand::PlaceBuilding {
        issuer: TEAM,
        kind: BuildingKind::Barracks,
        anchor: MapFixture::barracks_anchor(TEAM),
    };
    let gather_rations = PlayerCommand::Gather {
        issuer: TEAM,
        workers: vec![UnitId(1)],
        source: RATIONS,
    };

    for tick in 1..=300 {
        match tick {
            270 => {
                queue.borrow_mut().push(place_barracks.clone());
                // Automatic staffing recruits every idle worker; the tick-order
                // arithmetic below is staged for worker 2 alone, so the others
                // are stopped before the first tick (no re-staffing happens
                // without another placement).
                queue.borrow_mut().push(PlayerCommand::Units(UnitCommand {
                    issuer: TEAM,
                    units: vec![UnitId(1), UnitId(3), UnitId(4)],
                    kind: UnitCommandKind::Stop,
                }));
            }
            296 => queue.borrow_mut().push(gather_rations.clone()),
            _ => {}
        }
        apply_queued_test_commands(&mut world, &mut map);
        if tick == 296 {
            // The idle sweep may have re-staffed the gatherer onto the
            // Barracks since tick 270; the Gather command above replaces that
            // task. Park it one movement leg outside the assigned slot so only
            // this tick's movement step can complete the arrival the economy
            // step below must consume.
            let slot = match world.get::<WorkerTask>(gatherer) {
                Some(WorkerTask::ToSource { slot, .. }) => *slot,
                other => panic!("tick 296 must task the gatherer, got {other:?}"),
            };
            world.entity_mut(gatherer).insert((
                SimPosition::new(border_position(&map, slot)),
                MoveOrder {
                    waypoints: vec![map.cell_center(slot)],
                    next: 0,
                    goal: slot,
                    map_revision: map.revision(),
                    last_failed_replan: None,
                    confine: None,
                },
            ));
        }
        step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    }
    // The completion tick: both arrivals are visible to their consumers in
    // this same tick.
    assert!(
        matches!(
            world.get::<WorkerTask>(gatherer),
            Some(WorkerTask::Gathering { source }) if *source == RATIONS
        ),
        "the gather arrival must transition inside this tick's economy step"
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::Constructing { building, .. }) if *building == BARRACKS
        ),
        "the builder arrival must transition inside this tick's construction step"
    );
    assert!(
        world
            .get::<Building>(world.resource::<BuildingIndex>().entity(BARRACKS).unwrap())
            .unwrap()
            .construction
            .progress_seconds
            > 0.0,
        "construction advanced in the arrival tick"
    );

    // Production ran last: the rallied spawn exists and holds its MoveOrder,
    // but it still stands exactly on its spawn cell — movement already ran
    // this tick, so it cannot have marched.
    let spawned = world
        .resource::<UnitIndex>()
        .entity(UnitId(5))
        .expect("the trained worker spawned in this tick");
    let spawn_position = world.get::<SimPosition>(spawned).unwrap().current;
    let spawn_cell = map.world_to_cell(spawn_position);
    assert_eq!(
        spawn_position,
        map.cell_center(spawn_cell),
        "the rallied spawn must not move inside its completion tick"
    );
    assert!(
        world.get::<MoveOrder>(spawned).is_some(),
        "the rally order is installed inside the completion tick"
    );

    // One more tick through the canonical `step_tick`: the same unit has
    // now left its spawn cell, proving the movement step consumed the rally
    // order only from the next tick on.
    apply_queued_test_commands(&mut world, &mut map);
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_ne!(
        world.get::<SimPosition>(spawned).unwrap().current,
        spawn_position,
        "the rallied spawn must start marching on the next tick"
    );
}

/// Combat-before-economy is a correctness contract: in one tick a carrying
/// worker stands at its drop-off slot while combat destroys that drop-off.
/// The deposit at the dead slot must never land — the destruction retasks the
/// worker before the economy step reads its arrival. Moving combat after
/// economy makes this test fail: the stale deposit banks first.
#[test]
fn combat_destroys_the_dropoff_before_economy_deposits_at_it() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);

    // A second team-1 drop-off beside the Research Center's resource line so the
    // destroyed drop-off's worker has a same-team reroute target. Placed
    // through the public command path on the authored Depot slot and
    // completed instantly; BuildingId 2 follows the single seeded core.
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Depot,
            anchor: MapFixture::depot_anchor(TEAM),
        },
    );
    assert_eq!(placed.reject, None, "depot placement rejected");
    let depot_id = BuildingId(2);
    let depot = world.resource::<BuildingIndex>().entity(depot_id).unwrap();
    world
        .get_mut::<Building>(depot)
        .unwrap()
        .construction
        .complete = true;
    world.entity_mut(depot).insert(Dropoff { team: TEAM });

    // Carrying worker parked exactly at its Research Center drop-off slot —
    // a free cell on the west face of the central city's footprint.
    let core_anchor = MapFixture::team_starts()[0].research_center_anchor;
    let dropoff_slot = GridPos::new(core_anchor.x - 1, core_anchor.y + 1);
    let worker = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(worker).insert((
        SimPosition::new(map.cell_center(dropoff_slot)),
        Carry::Holding {
            kind: ResourceKind::Scrap,
            amount: std::num::NonZeroU32::new(6).unwrap(),
        },
        GatherProgress::default(),
        WorkerTask::ToDropoff {
            source: ResourceId(1),
            dropoff: RESEARCH_CENTER,
            slot: dropoff_slot,
        },
    ));

    // A raider in range of the Research Center with a direct attack order; the
    // killing blow lands in this tick's combat step.
    let raider = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(GridPos::new(dropoff_slot.x, dropoff_slot.y + 2)),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(raider).insert(CombatOrder::Attack {
        target: CombatTarget::Building(RESEARCH_CENTER),
        last_target_cell: None,
    });
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world.get_mut::<Health>(research_center).unwrap().current = 10;

    // The canonical tick under test: inside `step_tick`, combat runs
    // before movement and movement before economy, so the stale deposit at
    // the just-destroyed drop-off can never land.
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world
            .resource::<BuildingIndex>()
            .entity(RESEARCH_CENTER)
            .is_none(),
        "combat destroyed the drop-off inside this tick"
    );
    match world.get::<WorkerTask>(worker) {
        Some(WorkerTask::ToDropoff { dropoff, .. }) => assert_eq!(
            *dropoff, depot_id,
            "the worker was retasked to the surviving drop-off"
        ),
        other => panic!("expected a rerouted ToDropoff, got {other:?}"),
    }
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap,
        300 - 75,
        "the stale deposit at the just-destroyed drop-off must never land"
    );
}

#[test]
fn wave_spawn_is_acquired_and_hits_the_core_in_the_same_tick() {
    wave_spawn_hits_core_in_launch_tick(false);
}

/// The same ordering guarantee on the shipped fog-enabled path: the
/// director's spawn-time vision grant must put the core inside team-2
/// sight before `step_combat` runs, otherwise `acquire_target` rejects
/// every candidate until the end-of-tick visibility refresh.
#[test]
fn wave_spawn_is_acquired_and_hits_the_core_in_the_same_tick_under_fog() {
    wave_spawn_hits_core_in_launch_tick(true);
}

fn wave_spawn_hits_core_in_launch_tick(fog: bool) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    if fog {
        world.insert_resource(VisibilityMap::default());
    }

    // Move the core beside the authored north entry so wave 1 is already
    // inside attack range when it launches. This makes the chain order
    // observable: combat must run after the director in the spawn tick.
    let core_entity = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    let old = *world.get::<Footprint>(core_entity).unwrap();
    for cell in old.cells() {
        map.set_blocked(cell, false);
    }
    let north = EntryZone::North.anchor();
    let core = Footprint::new(GridPos::new(north.x - 2, north.y + 1), 4, 4);
    for cell in core.cells() {
        assert!(map.is_walkable(cell));
        map.set_blocked(cell, true);
    }
    world.entity_mut(core_entity).insert(core);
    world.get_mut::<Health>(core_entity).unwrap().current = 1;
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });
    if fog {
        refresh_visibility(&mut world, &map);
    }

    step_waves(&mut world, &mut map, SIM_STEP_SECONDS);
    assert_eq!(world.resource::<WaveState>().next_wave, 2);
    assert_eq!(world.resource::<UnitIndex>().iter().count(), 14);

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(grus_sim::MatchResult(TeamId(2)))
    );
    assert!(
        world
            .resource::<grus_sim::CombatEvents>()
            .0
            .iter()
            .any(|event| {
                event.target == CombatTarget::Building(RESEARCH_CENTER) && event.killed
            })
    );
}

/// Visibility contract of the construction boundary: a newly placed site
/// grants no vision of itself while incomplete, and completion turns the
/// footprint into a reveal origin. With every unit far from the site, the
/// granted vision can only come from the completed building.
#[test]
fn incomplete_site_grants_no_vision_and_completion_grants_it() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    // Fog opt-in for this contract test; normal Godot setup gains the map
    // in a later task.
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);

    // Scout the future site, then walk home: the ground stays explored but
    // falls out of current vision. Both cells keep fixed offsets from the
    // authored Research Center anchor so the scout geometry follows the city.
    let core_anchor = MapFixture::team_starts()[0].research_center_anchor;
    let site_anchor = GridPos::new(core_anchor.x - 32, core_anchor.y);
    let home_cell = GridPos::new(core_anchor.x - 45, core_anchor.y + 6);
    let site = Footprint::new(site_anchor, 2, 2); // Depot 2×2
    let builder = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();
    world
        .entity_mut(builder)
        .insert(SimPosition::new(map.cell_center(site_anchor)));
    refresh_visibility(&mut world, &map);
    world
        .entity_mut(builder)
        .insert(SimPosition::new(map.cell_center(home_cell)));
    refresh_visibility(&mut world, &map);
    assert!(explored_by(&world, TEAM, site));
    assert!(
        !visible_to(&world, TEAM, site),
        "scouted ground is explored but no longer currently visible"
    );

    // Placement on explored ground is accepted; the incomplete site grants
    // no vision of itself.
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Depot,
            anchor: site_anchor,
        },
    );
    assert_eq!(placed.reject, None, "placement on explored ground rejected");
    let depot = world
        .resource::<BuildingIndex>()
        .entity(BuildingId(2))
        .unwrap();
    // Live-state check: recompute fog so this assert sees the freshly
    // placed site, not the pre-placement map the last refresh produced.
    refresh_visibility(&mut world, &map);
    assert!(
        !visible_to(&world, TEAM, site),
        "a newly placed incomplete site grants no vision"
    );

    // Completion is what flips the site into a reveal origin — driven
    // through the real construction step (teleport the tasked builder onto
    // its stored slot, then step until the 20 s Depot job finishes;
    // the bound covers the full build plus float-error slack)
    // instead of poking `construction.complete` by hand.
    let slot = match world.get::<WorkerTask>(builder).unwrap() {
        WorkerTask::ToConstruction { slot, .. } => *slot,
        other => panic!("placed site must task its builder, got {other:?}"),
    };
    world
        .entity_mut(builder)
        .insert(SimPosition::new(map.cell_center(slot)));
    for _ in 0..450 {
        step_construction(&mut world, &map, SIM_STEP_SECONDS);
        if world.get::<Building>(depot).unwrap().construction.complete {
            break;
        }
    }
    assert!(
        world.get::<Building>(depot).unwrap().construction.complete,
        "the depot never completed through the real construction step"
    );
    refresh_visibility(&mut world, &map);
    assert!(
        visible_to(&world, TEAM, site),
        "construction completion grants vision"
    );
}

// ---- Canonical step_tick ordering ---------------------------------------

/// Three dug levels with a room of `kind` one fixed tick from completing
/// in L3's first slot: the completing tick under test must expose it to
/// this same tick's heat and research through the canonical order.
fn l3_with_room_completing_next_tick(kind: RoomKind) -> Underground {
    let mut room = Room::new(kind);
    room.progress_seconds = room_spec(kind).build_seconds as f32 - SIM_STEP_SECONDS;
    Underground {
        levels: vec![
            UndergroundLevel::default(),
            UndergroundLevel::default(),
            UndergroundLevel {
                slots: [Some(room), None, None, None],
            },
        ],
        excavation: None,
    }
}

/// A Geothermal Tap completing in the underground step reaches this same
/// tick's heat snapshot, and heat's consumers scale on it: with the surface
/// at a 15/17 deficit (seeded core supply 15 against core 10 + Barracks 3 +
/// two turrets 2 each), the completing tick's Tap adds +15 and restores
/// full efficiency, so the same tick's turret cooldowns and queue head run
/// at the full rate. If underground ran after heat — or heat after its
/// consumers — the tap's supply would arrive one tick late and every assert
/// fails.
#[test]
fn a_completing_tap_feeds_heat_and_its_consumers_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    let barracks = seed_completed_building(
        &mut world,
        &mut map,
        BARRACKS,
        BuildingKind::Barracks,
        MapFixture::barracks_anchor(TEAM),
    );
    let turret_one = seed_completed_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::GunTurret,
        MapFixture::depot_anchor(TEAM),
    );
    let turret_two = seed_completed_building(
        &mut world,
        &mut map,
        BuildingId(4),
        BuildingKind::GunTurret,
        GridPos::new(10, 60),
    );
    world.entity_mut(barracks).insert(ProductionQueue {
        jobs: VecDeque::from([ProductionJob {
            kind: ProductionKind::Unit(UnitKind::Worker),
        }]),
        ..ProductionQueue::default()
    });
    world.insert_resource(l3_with_room_completing_next_tick(RoomKind::GeothermalTap));

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    // The underground step completed the tap before heat ran: its +15 is
    // inside this tick's recomputed snapshot.
    let heat = world.resource::<HeatState>();
    assert_eq!(
        (heat.supply, heat.demand),
        (30, 17),
        "the completing tap's +15 must be inside this tick's heat snapshot"
    );
    assert_eq!(heat.efficiency(), 1.0);
    // …and this tick's combat and production consumers ran on it.
    let expected_cooldown = (1.0 - SIM_STEP_SECONDS).max(0.0);
    assert_eq!(
        world.get::<AttackCooldown>(turret_one),
        Some(&AttackCooldown(expected_cooldown)),
        "the turret cooldown must drain at the tap-restored full efficiency"
    );
    assert_eq!(
        world.get::<AttackCooldown>(turret_two),
        Some(&AttackCooldown(expected_cooldown))
    );
    let queue = world.get::<ProductionQueue>(barracks).unwrap();
    assert!(
        (queue.progress_seconds - SIM_STEP_SECONDS).abs() < 1e-6,
        "the queue head must advance at the tap-restored full efficiency, got {}",
        queue.progress_seconds
    );
}

/// A Lab completing in the underground step reaches this same tick's
/// research gain: the completing tick banks the warm surface term plus the
/// Lab's whole catalogue rate (0.1675), not the surface-only 0.1. If
/// underground ran after research, the Lab's rate would arrive one tick late.
#[test]
fn a_completing_lab_feeds_research_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    world.insert_resource(l3_with_room_completing_next_tick(RoomKind::Lab));

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    let lab_rate = room_spec(RoomKind::Lab).research_per_second;
    let expected = (RESEARCH_BASE_PER_SECOND + lab_rate) * f64::from(SIM_STEP_SECONDS);
    assert!(
        (world.resource::<ResearchState>().points - expected).abs() < 1e-9,
        "the completing tick must bank the Lab-boosted gain {expected}, got {}",
        world.resource::<ResearchState>().points
    );
    assert_eq!(
        research_rate(&world),
        RESEARCH_BASE_PER_SECOND + lab_rate,
        "the completed Lab stays in the one authoritative rate source"
    );
}

/// The combat-before-research tie contract with the underground in play: a
/// Lab completing this very tick would push the Lab-boosted passive gain
/// across the target, but combat runs first and the lethal hit on the core
/// settles Defeat before the research step can bank anything — the Result
/// gate freezes the accumulator with the Lab already complete.
#[test]
fn lethal_combat_wins_the_same_tick_tie_over_lab_boosted_research() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // A fraction under the target that this tick's Lab-boosted gain
    // (+0.1675) would cross — and a raider parked in range with a direct
    // attack order, the core one Guard hit from destruction.
    world.resource_mut::<ResearchState>().points = f64::from(RESEARCH_TARGET_POINTS) - 0.02;
    world.insert_resource(l3_with_room_completing_next_tick(RoomKind::Lab));
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    let raider_cell = free_perimeter_cell(
        &world,
        &map,
        *world.get::<Footprint>(research_center).unwrap(),
    );
    let raider = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(raider_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(raider).insert(CombatOrder::Attack {
        target: CombatTarget::Building(RESEARCH_CENTER),
        last_target_cell: None,
    });

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(MatchResult(TeamId(2))),
        "combat resolves the core's destruction before Lab-boosted research can finish"
    );
    assert_eq!(
        world.resource::<ResearchState>().points,
        f64::from(RESEARCH_TARGET_POINTS) - 0.02,
        "the settled Result froze the accumulator before the Lab-boosted gain"
    );
}

/// A lethal hit on the Research Center during a whole-second crossing settles
/// Defeat in combat, so the extracted `step_worker_sweep` must check
/// `gameplay_active` itself and spend no Scrap, clear no lost Gate mark and
/// assign no idle worker even though `sweep_due` is true.
#[test]
fn lethal_combat_freezes_the_same_tick_worker_sweep_and_gate_rebuild() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    world.insert_resource(WaveState {
        elapsed: 0.99,
        ..WaveState::default()
    });
    let lost_cell = {
        let city = starting_city_area();
        let rc = world
            .resource::<BuildingIndex>()
            .entity(RESEARCH_CENTER)
            .unwrap();
        let rc_footprint = *world.get::<Footprint>(rc).unwrap();
        let (gate_id, gate_entity, gate_cell) = world
            .resource::<BuildingIndex>()
            .iter()
            .find_map(|(id, entity)| {
                let building = world.get::<Building>(*entity)?;
                let footprint = world.get::<Footprint>(*entity)?;
                let p = footprint.anchor;
                let inside_city = p.x >= city.anchor.x
                    && p.x < city.anchor.x + i32::from(city.width)
                    && p.y >= city.anchor.y
                    && p.y < city.anchor.y + i32::from(city.height);
                (building.kind == BuildingKind::Gate && inside_city && p != rc_footprint.anchor)
                    .then_some((*id, *entity, p))
            })
            .expect("survival ring provides a city Gate");
        world.get_mut::<Health>(gate_entity).unwrap().current = 1;
        let gate_attacker_cell =
            free_perimeter_cell(&world, &map, *world.get::<Footprint>(gate_entity).unwrap());
        let gate_attacker = spawn_unit(
            &mut world,
            UnitId(99),
            TeamId(2),
            map.cell_center(gate_attacker_cell),
            UnitKind::Guard,
            unit_spec(UnitKind::Guard).speed,
        );
        world.entity_mut(gate_attacker).insert(CombatOrder::Attack {
            target: CombatTarget::Building(gate_id),
            last_target_cell: None,
        });
        step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
        gate_cell
    };
    assert_eq!(world.resource::<LostGates>().0, vec![lost_cell]);
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TEAM)
        .unwrap()
        .stockpile
        .scrap = 100;
    let scrap_before = world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap;
    let worker_entities: Vec<Entity> = world
        .resource::<UnitIndex>()
        .iter()
        .filter_map(|(_, entity)| {
            world
                .get::<Unit>(*entity)
                .is_some_and(|u| u.team == TEAM && u.kind == UnitKind::Worker)
                .then_some(*entity)
        })
        .collect();
    assert!(!worker_entities.is_empty());

    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    let raider_cell = free_perimeter_cell(
        &world,
        &map,
        *world.get::<Footprint>(research_center).unwrap(),
    );
    let raider = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(raider_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(raider).insert(CombatOrder::Attack {
        target: CombatTarget::Building(RESEARCH_CENTER),
        last_target_cell: None,
    });

    // Crosses 1.0 s (0.99 + 0.05 = 1.04), so `step_waves_tick` returns sweep_due = true.
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(MatchResult(TeamId(2)))
    );
    assert_eq!(
        world.resource::<LostGates>().0,
        vec![lost_cell],
        "Defeat must leave the lost Gate mark untouched"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap,
        scrap_before,
        "Defeat must spend no Scrap on a rebuild"
    );
    for worker in worker_entities {
        assert_eq!(
            world.get::<WorkerTask>(worker),
            Some(&WorkerTask::Idle),
            "Defeat must assign no idle worker during the sweep"
        );
    }
    assert!(map.is_walkable(lost_cell), "lost cell must remain unbuilt");
}

/// Directly seeds a completed Team-1 building, blocking its footprint and
/// registering the index — the same constructor the heat and combat unit
/// tests use. Gun turrets come with a mid-recovery `AttackCooldown(1.0)`.
fn seed_completed_building(
    world: &mut World,
    map: &mut GridMap,
    id: BuildingId,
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
                team: TEAM,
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
    if kind == BuildingKind::GunTurret {
        world.entity_mut(entity).insert(AttackCooldown(1.0));
    }
    entity
}

/// The position one movement leg away from `slot`'s centre, just inside a
/// walkable neighbour cell (past the shared cell border): `floor` maps to
/// that neighbour, but one 0.3-cell worker step toward the centre crosses
/// the border into the slot cell.
fn border_position(map: &GridMap, slot: GridPos) -> Vec2 {
    let center = map.cell_center(slot);
    for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
        if map.is_walkable(GridPos::new(slot.x + dx, slot.y + dy)) {
            return Vec2::new(center.x + dx as f32 * 0.6, center.y + dy as f32 * 0.6);
        }
    }
    panic!("no walkable neighbour beside slot {slot:?}");
}

/// A walkable cell on `footprint`'s immediate perimeter with no live unit
/// standing on it — close enough that any melee-range attacker strikes
/// from the spawn position. Derived from the live building so a fixture
/// relocation moves the firing position with it instead of stranding a
/// copied cell.
fn free_perimeter_cell(world: &World, map: &GridMap, footprint: Footprint) -> GridPos {
    let occupied: HashSet<GridPos> = world
        .resource::<UnitIndex>()
        .iter()
        .map(|(_, entity)| {
            map.world_to_cell(
                world
                    .get::<SimPosition>(*entity)
                    .expect("an indexed unit carries a SimPosition")
                    .current,
            )
        })
        .collect();
    footprint
        .perimeter_cells()
        .into_iter()
        .find(|cell| map.is_walkable(*cell) && !occupied.contains(cell))
        .expect("the live footprint must expose a free perimeter cell")
}

/// The cold surface of one tick: heat computed at the top of `step_tick`
/// must scale the SAME tick's turret cooldown drain and queue-head progress.
/// The seeded Research Center is poked incomplete so supply drops to 0 while
/// the seeded Barracks (3) and Gun Turret (2) hold demand at 5 — the 25%
/// floor. If heat ran after either consumer, they would read the seeded
/// default (full efficiency) and both asserts fail.
#[test]
fn heat_computed_in_the_tick_scales_combat_and_production_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world
        .get_mut::<Building>(research_center)
        .unwrap()
        .construction
        .complete = false;
    let barracks = seed_completed_building(
        &mut world,
        &mut map,
        BARRACKS,
        BuildingKind::Barracks,
        MapFixture::barracks_anchor(TEAM),
    );
    let turret = seed_completed_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::GunTurret,
        MapFixture::depot_anchor(TEAM),
    );
    world.entity_mut(barracks).insert(ProductionQueue {
        jobs: VecDeque::from([ProductionJob {
            kind: ProductionKind::Unit(UnitKind::Worker),
        }]),
        ..ProductionQueue::default()
    });

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    // step_heat recomputed the deficit inside this tick…
    let heat = world.resource::<HeatState>();
    assert_eq!((heat.supply, heat.demand), (0, 5));
    assert_eq!(heat.efficiency(), MIN_SURFACE_EFFICIENCY);
    // …and the same tick's combat and production consumed it.
    let expected_cooldown = (1.0 - SIM_STEP_SECONDS * MIN_SURFACE_EFFICIENCY).max(0.0);
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(expected_cooldown)),
        "the turret cooldown must drain at the recomputed floor efficiency"
    );
    let queue = world.get::<ProductionQueue>(barracks).unwrap();
    assert!(
        (queue.progress_seconds - SIM_STEP_SECONDS * MIN_SURFACE_EFFICIENCY).abs() < 1e-6,
        "the queue head must advance at the recomputed floor efficiency, got {}",
        queue.progress_seconds
    );
}

/// Movement arrival is visible to economy and construction inside the same
/// `step_tick`: both a gatherer and a builder start a fraction of a cell
/// outside their slots, so only the movement step can complete the arrival
/// the later steps must consume.
#[test]
fn movement_arrival_is_visible_to_construction_and_economy_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // Builder placed through the real command path, then parked one movement
    // leg outside the authored slot the placement routed it to. Placement
    // happens BEFORE the gatherer's order is stamped below: blocking the
    // footprint bumps the map revision, and a stale order would replan the
    // gatherer backwards in its one movement step.
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Barracks,
            anchor: MapFixture::barracks_anchor(TEAM),
        },
    );
    assert_eq!(placed.reject, None, "barracks placement rejected");

    // Gatherer one movement leg outside an immediate-perimeter slot of the
    // authored ration cache: the arrival must land ON the perimeter, or the
    // same tick's adjacency gate reroutes instead of gathering.
    let ration_cell = RESOURCES
        .iter()
        .find(|spawn| spawn.id == RATIONS)
        .expect("the authored ration cache")
        .cell;
    let gather_slot = GridPos::new(ration_cell.x - 1, ration_cell.y);
    let gatherer = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();
    world.entity_mut(gatherer).insert((
        SimPosition::new(border_position(&map, gather_slot)),
        GatherProgress::default(),
        WorkerTask::ToSource {
            source: RATIONS,
            slot: gather_slot,
        },
        MoveOrder {
            waypoints: vec![map.cell_center(gather_slot)],
            next: 0,
            goal: gather_slot,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));

    let builder = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();
    let (barracks_id, build_slot) = match world.get::<WorkerTask>(builder).unwrap() {
        WorkerTask::ToConstruction { building, slot, .. } => (*building, *slot),
        other => panic!("placement must task its builder, got {other:?}"),
    };
    world.entity_mut(builder).remove::<MoveOrder>();
    world.entity_mut(builder).insert((
        SimPosition::new(border_position(&map, build_slot)),
        MoveOrder {
            waypoints: vec![map.cell_center(build_slot)],
            next: 0,
            goal: build_slot,
            map_revision: map.revision(),
            last_failed_replan: None,
            confine: None,
        },
    ));

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        matches!(
            world.get::<WorkerTask>(gatherer),
            Some(WorkerTask::Gathering { source }) if *source == RATIONS
        ),
        "the gather arrival must transition inside this tick's economy step"
    );
    assert!(
        world.get::<GatherProgress>(gatherer).unwrap().0 > 0.0,
        "the same tick's economy step must gather after the arrival"
    );
    assert!(
        matches!(
            world.get::<WorkerTask>(builder),
            Some(WorkerTask::Constructing { building, .. }) if *building == barracks_id
        ),
        "the build arrival must transition inside this tick's construction step"
    );
    assert!(
        world
            .get::<Building>(
                world
                    .resource::<BuildingIndex>()
                    .entity(barracks_id)
                    .unwrap()
            )
            .unwrap()
            .construction
            .progress_seconds
            > 0.0,
        "the same tick's construction step must advance after the arrival"
    );
}

/// Construction completion feeds production in the same tick: the seeded
/// Research Center's population cap of 10 is exactly full, and a Bunkhouse
/// one tick from completion must raise the cap BEFORE the same tick's
/// production spawns the ready queue head. With production before
/// construction the spawn hits `PopulationFull` and no unit appears.
#[test]
fn construction_completion_feeds_production_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // Fill the cap: four seed workers plus six extras.
    for id in 10..=15 {
        spawn_unit(
            &mut world,
            UnitId(id),
            TEAM,
            Vec2::new(90.5, 20.5),
            UnitKind::Worker,
            unit_spec(UnitKind::Worker).speed,
        );
    }
    assert_eq!(population_used(&world, TEAM), 10);

    // A Worker one tick from completing on the Research Center queue.
    let enqueued = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::EnqueueUnit {
            issuer: TEAM,
            building: RESEARCH_CENTER,
            kind: UnitKind::Worker,
        },
    );
    assert_eq!(enqueued.reject, None, "enqueue rejected");
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world
        .get_mut::<ProductionQueue>(research_center)
        .unwrap()
        .progress_seconds = 15.0; // Worker train_seconds.

    // A Bunkhouse one tick from completing, its builder already Constructing
    // on the slot. Placement runs from the builder's start cell (no distance
    // gate — the builder keeps its authored start), and the Bunkhouse takes
    // the authored 2×2 depot slot: proven free ground on a fresh battlefield.
    let placed = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::PlaceBuilding {
            issuer: TEAM,
            kind: BuildingKind::Bunkhouse,
            anchor: MapFixture::depot_anchor(TEAM),
        },
    );
    assert_eq!(placed.reject, None, "bunkhouse placement rejected");
    let builder = world.resource::<UnitIndex>().entity(UnitId(2)).unwrap();
    let bunkhouse_id = BuildingId(2);
    let bunkhouse = world
        .resource::<BuildingIndex>()
        .entity(bunkhouse_id)
        .unwrap();
    let slot = match world.get::<WorkerTask>(builder).unwrap() {
        WorkerTask::ToConstruction { slot, .. } => *slot,
        other => panic!("placed site must task its builder, got {other:?}"),
    };
    world.entity_mut(builder).remove::<MoveOrder>();
    world.entity_mut(builder).insert((
        SimPosition::new(map.cell_center(slot)),
        WorkerTask::Constructing {
            building: bunkhouse_id,
            resume: None,
        },
    ));
    world
        .get_mut::<Building>(bunkhouse)
        .unwrap()
        .construction
        .progress_seconds = 15.0; // Bunkhouse build_seconds.

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world
            .get::<Building>(bunkhouse)
            .unwrap()
            .construction
            .complete,
        "the Bunkhouse must complete inside this tick's construction step"
    );
    assert!(
        world.resource::<UnitIndex>().entity(UnitId(5)).is_some(),
        "the queue head must spawn in the same tick the cap rose"
    );
    let queue = world.get::<ProductionQueue>(research_center).unwrap();
    assert!(queue.jobs.is_empty(), "the ready job must complete");
    assert_eq!(queue.progress_seconds, 0.0);
}

/// A `World` without `HeatState` must not panic and must run both cold-
/// sensitive consumers at the full rate — the neutral `surface_efficiency`
/// fallback. Called directly (no `step_tick`): inside the canonical tick
/// `step_heat` always re-inserts the state, so absence is only observable at
/// the consumer level.
#[test]
fn missing_heat_state_gives_production_and_combat_the_full_rate() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.remove_resource::<HeatState>();
    let barracks = seed_completed_building(
        &mut world,
        &mut map,
        BARRACKS,
        BuildingKind::Barracks,
        MapFixture::barracks_anchor(TEAM),
    );
    let turret = seed_completed_building(
        &mut world,
        &mut map,
        BuildingId(3),
        BuildingKind::GunTurret,
        MapFixture::depot_anchor(TEAM),
    );
    world.entity_mut(barracks).insert(ProductionQueue {
        jobs: VecDeque::from([ProductionJob {
            kind: ProductionKind::Unit(UnitKind::Worker),
        }]),
        ..ProductionQueue::default()
    });

    step_combat(&mut world, &mut map, SIM_STEP_SECONDS);
    step_production(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world.get_resource::<HeatState>().is_none(),
        "the consumer-level scenario must keep HeatState absent"
    );
    let expected_cooldown = (1.0 - SIM_STEP_SECONDS).max(0.0);
    assert_eq!(
        world.get::<AttackCooldown>(turret),
        Some(&AttackCooldown(expected_cooldown)),
        "absent HeatState must leave the turret cooldown at full rate"
    );
    let queue = world.get::<ProductionQueue>(barracks).unwrap();
    assert!(
        (queue.progress_seconds - SIM_STEP_SECONDS).abs() < 1e-6,
        "absent HeatState must leave the queue head at full rate, got {}",
        queue.progress_seconds
    );
}

/// Research is the third same-tick heat consumer: totals computed at the
/// top of `step_tick` must scale this tick's research gain. The seeded
/// Research Center is poked incomplete so supply drops to 0 while the
/// seeded Barracks holds demand at 3 — the 25% floor. If research ran
/// before heat it would read the seeded default (full efficiency) and
/// bank ~0.1 points, not the floored ~0.025.
#[test]
fn heat_computed_in_the_tick_scales_research_in_the_same_tick() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world
        .get_mut::<Building>(research_center)
        .unwrap()
        .construction
        .complete = false;
    seed_completed_building(
        &mut world,
        &mut map,
        BARRACKS,
        BuildingKind::Barracks,
        MapFixture::barracks_anchor(TEAM),
    );

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    let expected =
        RESEARCH_BASE_PER_SECOND * f64::from(MIN_SURFACE_EFFICIENCY) * f64::from(SIM_STEP_SECONDS);
    assert_eq!(
        world.resource::<HeatState>().efficiency(),
        MIN_SURFACE_EFFICIENCY
    );
    assert!(
        (world.resource::<ResearchState>().points - expected).abs() < 1e-9,
        "research must advance at the recomputed floor efficiency, got {}",
        world.resource::<ResearchState>().points
    );
}

/// Combat-before-research is the same-tick tie contract: a lethal hit on
/// the Research Center in the tick passive research would reach the
/// target settles Defeat first, and the Result gate then freezes the
/// research step before it can add. With research before combat the
/// winner would read Team 1 instead.
#[test]
fn lethal_combat_wins_the_same_tick_tie_over_research() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // Research a fraction under the target — this tick's warm gain would
    // cross it — and a raider parked in range with a direct attack order,
    // the core one Guard hit from destruction. The firing cell derives
    // from the live core footprint so a fixture relocation cannot strand it.
    world.resource_mut::<ResearchState>().points = f64::from(RESEARCH_TARGET_POINTS) - 0.05;
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    let raider_cell = free_perimeter_cell(
        &world,
        &map,
        *world.get::<Footprint>(research_center).unwrap(),
    );
    let raider = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(raider_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(raider).insert(CombatOrder::Attack {
        target: CombatTarget::Building(RESEARCH_CENTER),
        last_target_cell: None,
    });

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(MatchResult(TeamId(2))),
        "combat resolves the core's destruction before research can finish"
    );
    assert!(
        world.resource::<ResearchState>().points < f64::from(RESEARCH_TARGET_POINTS),
        "the settled Result froze the accumulator before this tick's gain"
    );
}

/// Command-before-combat is the other side of the same-tick tie contract:
/// an accepted Analyze that reaches the target settles Team-1 Victory
/// inside the command phase, BEFORE the next tick runs. The following
/// `step_tick` then leaves the settled Result alone — combat is frozen by
/// the session gate, so a raider already parked in lethal range never
/// lands its blow: the core survives and the winner stays Team 1. The
/// reverse ordering is what `lethal_combat_wins_the_same_tick_tie_over_research`
/// pins for the command-free case.
#[test]
fn winning_analyze_survives_the_next_ticks_lethal_blow() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // One Analyze short of the target so the accepted command's +90
    // crosses it; a raider already on the core's perimeter with a direct
    // attack order, the core one Guard hit from destruction.
    world.resource_mut::<ResearchState>().points = f64::from(RESEARCH_TARGET_POINTS) - 1.0;
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TEAM)
        .unwrap()
        .stockpile
        .crystals = ANALYZE_COST.crystals;
    let research_center = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .unwrap();
    world.get_mut::<Health>(research_center).unwrap().current = 10;
    let raider_cell = free_perimeter_cell(
        &world,
        &map,
        *world.get::<Footprint>(research_center).unwrap(),
    );
    let raider = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(raider_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(raider).insert(CombatOrder::Attack {
        target: CombatTarget::Building(RESEARCH_CENTER),
        last_target_cell: None,
    });

    // The winning command resolves inside `apply_player_command` — the
    // same command-phase path the bridge drains before every fixed step.
    let accepted = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Analyze {
            issuer: TEAM,
            building: RESEARCH_CENTER,
        },
    );
    assert_eq!(accepted.reject, None, "the winning Analyze rejected");
    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(MatchResult(TEAM)),
        "the accepted Analyze must settle Victory inside the command phase"
    );

    // The would-be-lethal tick: the settled Result freezes combat before
    // the parked raider can strike, so the core is never hit and Team 1's
    // Victory stands — no result is ever rewritten.
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert_eq!(
        world.resource::<MatchSession>().phase,
        MatchPhase::Result(MatchResult(TEAM)),
        "the settled Victory must survive the would-be-lethal tick"
    );
    let core_entity = world
        .resource::<BuildingIndex>()
        .entity(RESEARCH_CENTER)
        .expect("the frozen tick destroyed the Research Center");
    assert!(
        world.get::<Health>(core_entity).unwrap().current > 0,
        "the frozen tick's parked raider hit the core"
    );
}

/// Waves run before research inside `step_tick`: a launch due this tick
/// plans its roster against the points banked BEFORE the tick, so the
/// end-of-tick gain that crosses the 75% mark cannot boost the wave
/// already committed. The NEXT launch — any later tick — sees the crossed
/// threshold and spends the boosted budget.
#[test]
fn a_wave_launched_before_this_ticks_research_gain_stays_unboosted() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    // A fraction under the 75% mark (26,250 points): this tick's warm
    // +0.1 gain crosses it — but only in the research step, after the
    // wave step already launched the due wave on the base budget.
    world.resource_mut::<ResearchState>().points =
        f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)) - 0.05;
    world.insert_resource(WaveState {
        elapsed: 299.95,
        next_wave: 1,
    });

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world.resource::<ResearchState>().points
            >= f64::from(unlock_points(RESEARCH_WAVE_BOOST_PERCENT)),
        "the same tick's research step crossed the 75% mark after the launch"
    );
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len() as u64,
        plan_roster(1, wave_budget(1)).total_units(),
        "the wave due this tick committed before the crossing — base roster"
    );

    // The next due launch reads the crossed threshold: wave 2 spends
    // floor(17 × 3 / 2) = 25, the boosted roster.
    world.insert_resource(WaveState {
        elapsed: 399.95,
        next_wave: 2,
    });

    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    let boosted_two = plan_roster(
        2,
        wave_budget(2) * RESEARCH_WAVE_BOOST_NUMERATOR / RESEARCH_WAVE_BOOST_DENOMINATOR,
    );
    assert_eq!(
        live_alien_ids(&world, TeamId(2)).len() as u64,
        plan_roster(1, wave_budget(1)).total_units() + boosted_two.total_units(),
        "the next launch saw the crossed threshold and spent the boost"
    );
}

/// A Gate damaged in this tick's combat heals in the same tick's construction
/// when builders are working. The prefilled repair progress is one tiny
/// builder step short of a 20-HP Gate chunk; if construction ran before
/// combat, the Gate would heal to full and release its builders before the
/// hit, ending at 590 instead of 600.
#[test]
fn combat_damaged_gate_heals_in_the_same_ticks_construction_when_builders_work() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    world.insert_resource(MatchSession {
        phase: MatchPhase::Playing,
    });

    let (gate_id, gate_entity) = world
        .resource::<BuildingIndex>()
        .iter()
        .find_map(|(id, entity)| {
            (world.get::<Building>(*entity)?.kind == BuildingKind::Gate).then_some((*id, *entity))
        })
        .expect("the seeded ring has Gates");
    world.get_mut::<Health>(gate_entity).unwrap().current = 595;
    world
        .entity_mut(gate_entity)
        .insert(grus_sim::buildings::RepairProgress(19.0));
    for id in [UnitId(1), UnitId(2), UnitId(3)] {
        let worker = world.resource::<UnitIndex>().entity(id).unwrap();
        world.entity_mut(worker).insert(WorkerTask::Constructing {
            building: gate_id,
            resume: None,
        });
    }

    let gate_cell = world.get::<Footprint>(gate_entity).unwrap().anchor;
    let attacker_cell = Footprint::new(gate_cell, 1, 1)
        .perimeter_cells()
        .into_iter()
        .find(|cell| map.is_walkable(*cell))
        .expect("a Gate perimeter cell is walkable");
    let attacker = spawn_unit(
        &mut world,
        UnitId(100),
        TeamId(2),
        map.cell_center(attacker_cell),
        UnitKind::Guard,
        unit_spec(UnitKind::Guard).speed,
    );
    world.entity_mut(attacker).insert(CombatOrder::Attack {
        target: CombatTarget::Building(gate_id),
        last_target_cell: None,
    });

    let scrap_before = world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap;
    step_tick(&mut world, &mut map, SIM_STEP_SECONDS);

    assert!(
        world
            .resource::<CombatEvents>()
            .0
            .iter()
            .any(|event| event.target == CombatTarget::Building(gate_id) && event.damage > 0),
        "combat must have damaged the Gate inside this tick"
    );
    assert_eq!(
        world.get::<Health>(gate_entity).unwrap().current,
        building_spec(BuildingKind::Gate).max_health,
        "this tick's construction must heal the Gate combat just damaged"
    );
    assert_eq!(
        world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap,
        scrap_before - 1,
        "the same tick's construction spent 1 Scrap on the 20 HP chunk"
    );
}
