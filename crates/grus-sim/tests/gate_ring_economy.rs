//! An outside gatherer must keep depositing at the Research Center
//! after a Wall ring + Gate closes around it.

use bevy::prelude::World;
use grus_sim::catalog::{building_spec, unit_spec};
use grus_sim::{
    BuildingKind, Carry, GatherProgress, GridMap, GridPos, MapFixture, MoveOrder, PlayerCommand,
    ResourceId, SIM_STEP_SECONDS, SimPosition, TeamEconomy, TeamId, UnitId, UnitIndex, UnitKind,
    WorkerTask, apply_player_command, seed_skirmish, spawn_unit, step_construction, step_economy,
    step_movement,
};

const TEAM: TeamId = TeamId(1);
const SCRAP: ResourceId = ResourceId(3); // core_cell(-6, 6) -> (120,100)

fn scrap(world: &World) -> u32 {
    world.resource::<TeamEconomy>().0[&TEAM].stockpile.scrap
}

fn drive(world: &mut World, map: &mut GridMap, ticks: usize) {
    for _ in 0..ticks {
        step_movement(world, map, SIM_STEP_SECONDS);
        step_economy(world, map, SIM_STEP_SECONDS);
        step_construction(world, map, SIM_STEP_SECONDS);
    }
}

/// The source the worker is gathering or will resume gathering: a
/// construction task conscripted mid-loop keeps its source in `resume`, so
/// borrowing the gatherer for a ring wall does not break its loop.
fn gathering_source(world: &World, worker: UnitId) -> Option<ResourceId> {
    let entity = world.resource::<UnitIndex>().entity(worker)?;
    match world.get::<WorkerTask>(entity)? {
        WorkerTask::ToSource { source, .. }
        | WorkerTask::Gathering { source }
        | WorkerTask::ToDropoff { source, .. } => Some(*source),
        WorkerTask::ToConstruction { resume, .. } | WorkerTask::Constructing { resume, .. } => {
            *resume
        }
        WorkerTask::Idle => None,
    }
}

#[test]
fn gatherer_deposits_through_gate_after_ring_closes() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);

    let gatherer_entity = world.resource::<UnitIndex>().entity(UnitId(1)).unwrap();

    // Send worker 1 to the southern salvage before any wall exists.
    let outcome = apply_player_command(
        &mut world,
        &mut map,
        PlayerCommand::Gather {
            issuer: TEAM,
            workers: vec![UnitId(1)],
            source: SCRAP,
        },
    );
    assert_eq!(outcome.accepted_units, vec![UnitId(1)]);
    drive(&mut world, &mut map, 400); // ~20 sim-s: reaches the source

    // Ring geometry mirrors the smoke: RC anchor from the team-start table,
    // ring at +/-2..+5 around the 4x4 footprint.
    let start = MapFixture::team_starts()[0];
    let rc_anchor = start.research_center_anchor;
    let ring_min = GridPos::new(rc_anchor.x - 2, rc_anchor.y - 2);
    let ring_max = GridPos::new(rc_anchor.x + 5, rc_anchor.y + 5);
    let gate = GridPos::new(rc_anchor.x + 2, ring_min.y);

    let mut ring = vec![gate];
    for x in ring_min.x..=ring_max.x {
        for cell in [GridPos::new(x, ring_min.y), GridPos::new(x, ring_max.y)] {
            if !ring.contains(&cell) {
                ring.push(cell);
            }
        }
    }
    for y in (ring_min.y + 1)..ring_max.y {
        ring.push(GridPos::new(ring_min.x, y));
        ring.push(GridPos::new(ring_max.x, y));
    }
    assert_eq!(ring.len(), 28);

    // Give automatic staffing four non-gathering builders. Before every
    // placement they are put back on the fixture's interior worker cells as
    // idle workers, so the new site's four-builder cap fills from them while
    // worker 1 keeps its real gathering loop. The reset also keeps en-route
    // builders and their goals off later ring cells; worker 1 is never reset.
    let builder_cells = start.workers;
    let extra_builder = spawn_unit(
        &mut world,
        UnitId(5),
        TEAM,
        map.cell_center(builder_cells[0]),
        UnitKind::Worker,
        unit_spec(UnitKind::Worker).speed,
    );
    world.entity_mut(extra_builder).insert((
        Carry::Empty,
        GatherProgress::default(),
        WorkerTask::Idle,
    ));

    // Place the Gate first, then walls as fast as the sim accepts them,
    // driving a few ticks between placements like the real smoke.
    let scrap_before_ring = i64::from(scrap(&world));
    let mut ring_cost = 0_i64;
    for (i, cell) in ring.iter().enumerate() {
        for (worker_offset, builder_cell) in builder_cells.iter().enumerate() {
            let worker_id = UnitId(worker_offset as u32 + 2);
            let builder = world
                .resource::<UnitIndex>()
                .entity(worker_id)
                .expect("ring builder registered");
            world.entity_mut(builder).insert((
                SimPosition::new(map.cell_center(*builder_cell)),
                WorkerTask::Idle,
            ));
            world.entity_mut(builder).remove::<MoveOrder>();
        }

        // A natural gatherer may be crossing a future wall cell. Wait for it
        // to step off instead of rejecting that placement or resetting its task.
        let mut clearance_ticks = 0;
        while world
            .get::<SimPosition>(gatherer_entity)
            .is_some_and(|position| map.world_to_cell(position.current) == *cell)
        {
            clearance_ticks += 1;
            assert!(
                clearance_ticks <= 40,
                "gatherer never cleared ring cell {cell:?}"
            );
            drive(&mut world, &mut map, 1);
        }

        let kind = if *cell == gate {
            BuildingKind::Gate
        } else {
            BuildingKind::Wall
        };
        ring_cost += i64::from(building_spec(kind).cost.scrap);
        let outcome = apply_player_command(
            &mut world,
            &mut map,
            PlayerCommand::PlaceBuilding {
                issuer: TEAM,
                kind,
                anchor: *cell,
            },
        );
        assert_eq!(outcome.reject, None, "placement {i} at {cell:?} rejected");
        assert_eq!(
            gathering_source(&world, UnitId(1)),
            Some(SCRAP),
            "placement {i} pulled the gatherer onto construction"
        );
        drive(&mut world, &mut map, 40); // 2 sim-s between placements
    }

    // Ring spending is added back because the stockpile is net of construction
    // costs: any positive remainder is scrap worker 1 banked while the ring was
    // being placed, before the post-closure proof begins.
    let deposited_during_placement = i64::from(scrap(&world)) + ring_cost - scrap_before_ring;
    assert!(
        deposited_during_placement > 0,
        "gatherer banked no scrap during ring placement (net {deposited_during_placement})"
    );
    assert_eq!(
        gathering_source(&world, UnitId(1)),
        Some(SCRAP),
        "ring placement left the gatherer away from its source loop"
    );

    // The ring is now fully placed. Placement itself blocks the Wall cells and
    // opens the Gate to its owner, so deposits after this point must use the
    // Gate corridor even before construction completion. Give the gatherer
    // room to keep hauling.
    let at_closure = scrap(&world);
    drive(&mut world, &mut map, 20000);
    let deposited_after_closure = scrap(&world) - at_closure;
    assert!(
        deposited_after_closure >= 100,
        "gatherer stalled: only {deposited_after_closure} scrap deposited after the ring closed \
         (gatherer={:?})",
        world.get::<WorkerTask>(gatherer_entity)
    );
}
