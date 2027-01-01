use bevy::math::Vec2;
use bevy::prelude::{Entity, World};

use super::*;
use crate::buildings::ConstructionState;
use crate::catalog::{BuildingKind, unit_spec};
use crate::commands::spawn_unit;
use crate::fixture::{
    ENTRY_ZONES, MAP_HEIGHT, MAP_WIDTH, MapFixture, RESOURCES, ResourceSpawn, seed_skirmish,
    seed_survival, starting_city_area, starting_wall_gates,
};
use crate::ids::{ResourceId, UnitId};

/// The authored skirmish seed with no visibility inserted: pure-sim tests run
/// with full information until they opt in.
fn seeded() -> (World, GridMap) {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_skirmish(&mut world, &mut map, &fixture);
    (world, map)
}

fn lone_unit_world(team: TeamId, cell: GridPos) -> (World, GridMap) {
    let mut world = World::new();
    spawn_unit(
        &mut world,
        UnitId(1),
        team,
        Vec2::new(cell.x as f32 + 0.5, cell.y as f32 + 0.5),
        crate::catalog::UnitKind::Worker,
        unit_spec(crate::catalog::UnitKind::Worker).speed,
    );
    (world, GridMap::new(MAP_WIDTH, MAP_HEIGHT))
}

fn single_unit_entity(world: &mut World) -> Entity {
    let mut query = world.query::<(Entity, &crate::movement::Unit)>();
    query.iter(world).next().unwrap().0
}

#[test]
fn initial_reveal_shows_the_human_core_and_hides_entry_zones() {
    let (mut world, map) = seeded();
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);

    let visibility = world.resource::<VisibilityMap>();
    let own_start = MapFixture::team_starts()[0];
    assert_eq!(
        visibility.cell_state(TeamId(1), own_start.research_center_anchor),
        CellVisibility::Visible,
        "own Research Center footprint is visible after initial reveal"
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), ENTRY_ZONES[0].1),
        CellVisibility::Unexplored,
        "alien entry anchors stay unexplored before aliens arrive"
    );
    assert_eq!(
        visibility.cell_state(TeamId(2), own_start.research_center_anchor),
        CellVisibility::Unexplored,
        "team 2 without live entities sees nothing"
    );
    assert_eq!(visibility.revision, 1, "initial reveal changes state");
}

/// The walled Start case: the completed perimeter reveals its band at
/// Start and the explored city marks its interior Explored — the Research
/// Center, every Gate with both sides of its vision band, and the north
/// exterior deposits 20/21 are Visible; the inner deposits (deposit 14
/// included) are Explored; exterior deposits 23/29 and every entry anchor
/// stay Unexplored.
#[test]
fn walled_start_explores_the_city_and_reveals_the_ring_band() {
    let fixture = MapFixture::battlefield();
    let mut map = fixture.map.clone();
    let mut world = World::new();
    seed_survival(&mut world, &mut map, &fixture);
    world.insert_resource(crate::session::MatchSession {
        phase: crate::session::MatchPhase::Start,
    });
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);
    explore_area(&mut world, &map, TeamId(1), starting_city_area());

    let visibility = world.resource::<VisibilityMap>();
    let own_start = MapFixture::team_starts()[0];
    assert_eq!(
        visibility.cell_state(TeamId(1), own_start.research_center_anchor),
        CellVisibility::Visible,
        "the Research Center is visible at the walled Start"
    );

    for gate in starting_wall_gates() {
        assert_eq!(
            visibility.cell_state(TeamId(1), gate),
            CellVisibility::Visible,
            "starting Gate {gate:?} is Visible"
        );
    }

    let gate = starting_wall_gates()[0];
    let center = GridPos::new(
        own_start.research_center_anchor.x + 2,
        own_start.research_center_anchor.y + 2,
    );
    // The gate's inward normal: north/south gates share the center column,
    // east/west gates share the center row.
    let step = if gate.x == center.x {
        GridPos::new(0, (center.y - gate.y).signum())
    } else {
        GridPos::new((center.x - gate.x).signum(), 0)
    };
    for (name, cell) in [
        ("gate", gate),
        (
            "inside neighbour",
            GridPos::new(gate.x + step.x, gate.y + step.y),
        ),
        (
            "outside neighbour",
            GridPos::new(gate.x - step.x, gate.y - step.y),
        ),
        (
            "inside band edge",
            GridPos::new(
                gate.x + step.x * VISION_RADIUS_CELLS,
                gate.y + step.y * VISION_RADIUS_CELLS,
            ),
        ),
        (
            "outside band edge",
            GridPos::new(
                gate.x - step.x * VISION_RADIUS_CELLS,
                gate.y - step.y * VISION_RADIUS_CELLS,
            ),
        ),
    ] {
        assert_eq!(
            visibility.cell_state(TeamId(1), cell),
            CellVisibility::Visible,
            "{name} cell {cell:?} of the gate band must be Visible"
        );
    }

    let resource = |id: u32| {
        RESOURCES
            .iter()
            .find(|spawn| spawn.id.0 == id)
            .unwrap_or_else(|| panic!("authored deposit {id}"))
            .cell
    };
    for id in 7..=18 {
        assert_eq!(
            visibility.cell_state(TeamId(1), resource(id)),
            CellVisibility::Explored,
            "inner deposit {id} (deposit 14 included) is Explored at Start"
        );
    }
    for id in [20, 21] {
        assert_eq!(
            visibility.cell_state(TeamId(1), resource(id)),
            CellVisibility::Visible,
            "north exterior deposit {id} sits inside the ring band"
        );
    }
    for id in [23, 29] {
        assert_eq!(
            visibility.cell_state(TeamId(1), resource(id)),
            CellVisibility::Unexplored,
            "exterior deposit {id} stays Unexplored at Start"
        );
    }
    for (zone, anchor) in ENTRY_ZONES {
        assert_eq!(
            visibility.cell_state(TeamId(1), anchor),
            CellVisibility::Unexplored,
            "{zone:?} entry anchor stays Unexplored at the walled Start"
        );
    }
}

/// `explore_area` marks only its in-bounds cells Explored (never Visible),
/// bumps the revisions only on change, clips away out-of-bounds cells so
/// `packed_cell_states` stays safe, and is a no-op without a `VisibilityMap`.
#[test]
fn explore_area_marks_only_explored_in_bounds_cells() {
    let mut world = World::new();
    let map = GridMap::new(8, 8);
    world.insert_resource(VisibilityMap::default());

    let interior = Footprint::new(GridPos::new(2, 2), 3, 2);
    explore_area(&mut world, &map, TeamId(1), interior);

    let visibility = world.resource::<VisibilityMap>();
    let vision = &visibility.teams[&TeamId(1)];
    assert_eq!(vision.explored.len(), 6);
    assert!(
        vision.visible.is_empty(),
        "explore_area must never mark cells Visible"
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(2, 2)),
        CellVisibility::Explored
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(4, 3)),
        CellVisibility::Explored
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(5, 2)),
        CellVisibility::Unexplored,
        "a cell outside the area stays Unexplored"
    );
    assert_eq!(
        visibility.cell_state(TeamId(2), GridPos::new(2, 2)),
        CellVisibility::Unexplored,
        "exploration is scoped to the named team"
    );
    assert_eq!(visibility.team_revision(TeamId(1)), 1);
    assert_eq!(visibility.revision(), 1);

    // Re-exploring an already-explored area changes nothing.
    explore_area(&mut world, &map, TeamId(1), interior);
    let visibility = world.resource::<VisibilityMap>();
    assert_eq!(visibility.team_revision(TeamId(1)), 1);
    assert_eq!(visibility.revision(), 1);

    // Areas overlapping the top-left and bottom-right map edges store only
    // their in-bounds cells, and packing never panics.
    explore_area(
        &mut world,
        &map,
        TeamId(1),
        Footprint::new(GridPos::new(-2, -1), 4, 3),
    );
    let visibility = world.resource::<VisibilityMap>();
    let vision = &visibility.teams[&TeamId(1)];
    assert!(
        vision.explored.iter().all(|cell| map.in_bounds(*cell)),
        "no out-of-bounds cell may enter the explored set"
    );
    assert_eq!(vision.explored.len(), 10, "the 2×2 clipped corner adds 4");
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(0, 0)),
        CellVisibility::Explored
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(1, 1)),
        CellVisibility::Explored
    );
    assert_eq!(visibility.team_revision(TeamId(1)), 2);
    assert_eq!(visibility.revision(), 2);

    explore_area(
        &mut world,
        &map,
        TeamId(1),
        Footprint::new(GridPos::new(6, 6), 4, 4),
    );
    let visibility = world.resource::<VisibilityMap>();
    let vision = &visibility.teams[&TeamId(1)];
    assert_eq!(vision.explored.len(), 14);
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(7, 7)),
        CellVisibility::Explored
    );
    assert_eq!(visibility.team_revision(TeamId(1)), 3);
    assert_eq!(visibility.revision(), 3);
    let states = visibility.packed_cell_states(TeamId(1), map.width(), map.height());
    assert_eq!(states.len(), 64);
    assert_eq!(states[(7 * map.width() + 7) as usize], 1);

    // Without a VisibilityMap the call is a no-op.
    let mut world = World::new();
    explore_area(&mut world, &map, TeamId(1), interior);
    assert!(world.get_resource::<VisibilityMap>().is_none());
}

#[test]
fn authored_start_resources_are_explored_and_expansions_are_not() {
    let (mut world, map) = seeded();
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);

    // Safe-source ownership is the authored TeamStart membership — never an
    // x<64 side inference: the central human city's safe ring may straddle
    // the midline. The human sees its six safe sources; every expansion and
    // exterior deposit stays Unexplored.
    let resources: std::collections::HashMap<ResourceId, ResourceSpawn> =
        RESOURCES.iter().map(|spawn| (spawn.id, *spawn)).collect();
    for start in MapFixture::team_starts() {
        let other = if start.team == TeamId(1) {
            TeamId(2)
        } else {
            TeamId(1)
        };
        for id in MapFixture::safe_source_ids(start.team) {
            let spawn = resources[&id];
            assert!(
                visible_to(&world, start.team, spawn.cell),
                "safe source at {:?} must be visible to its owner {team:?}",
                spawn.cell,
                team = start.team
            );
            assert!(explored_by(&world, start.team, spawn.cell));
            assert!(
                !explored_by(&world, other, spawn.cell),
                "safe source at {:?} must stay unknown to {other:?}",
                spawn.cell
            );
        }
    }
    // Every non-safe deposit — the inner expansion clusters, the northwest
    // scout and the four exterior clusters — stays Unexplored for both
    // teams.
    let safe: std::collections::HashSet<ResourceId> = MapFixture::team_starts()
        .iter()
        .flat_map(|start| MapFixture::safe_source_ids(start.team))
        .collect();
    for spawn in RESOURCES.iter().filter(|spawn| !safe.contains(&spawn.id)) {
        assert!(
            !explored_by(&world, TeamId(1), spawn.cell),
            "non-safe resource at {:?} must be unexplored for team 1",
            spawn.cell
        );
        assert!(!explored_by(&world, TeamId(2), spawn.cell));
    }
}

#[test]
fn exploration_is_retained_but_current_vision_is_lost_after_moving_away() {
    let (mut world, map) = lone_unit_world(TeamId(1), GridPos::new(20, 20));
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);
    assert_eq!(world.resource::<VisibilityMap>().revision, 1);
    assert!(visible_to(&world, TeamId(1), GridPos::new(20, 20)));

    // Teleport the lone unit far away without stepping movement.
    let entity = single_unit_entity(&mut world);
    world.get_mut::<SimPosition>(entity).unwrap().current = Vec2::new(80.5, 80.5);

    refresh_visibility(&mut world, &map);

    let visibility = world.resource::<VisibilityMap>();
    assert_eq!(
        visibility.revision, 2,
        "losing and gaining cells is a change"
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(20, 20)),
        CellVisibility::Explored,
        "explored state is retained after moving away"
    );
    assert_eq!(
        visibility.cell_state(TeamId(1), GridPos::new(80, 80)),
        CellVisibility::Visible,
    );
    assert!(explored_by(&world, TeamId(1), GridPos::new(20, 20)));
    assert!(!visible_to(&world, TeamId(1), GridPos::new(20, 20)));
}

#[test]
fn revision_is_stable_when_nothing_changes() {
    let (mut world, map) = seeded();
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);
    let revision = world.resource::<VisibilityMap>().revision;
    assert_eq!(revision, 1);

    refresh_visibility(&mut world, &map);
    assert_eq!(
        world.resource::<VisibilityMap>().revision,
        revision,
        "a refresh over an unchanged world must not bump the revision"
    );
}

#[test]
fn team_revisions_ignore_other_team_only_churn() {
    let mut world = World::new();
    let map = GridMap::new(64, 64);
    let human = spawn_unit(
        &mut world,
        UnitId(1),
        TeamId(1),
        Vec2::new(20.5, 20.5),
        crate::catalog::UnitKind::Worker,
        unit_spec(crate::catalog::UnitKind::Worker).speed,
    );
    let alien = spawn_unit(
        &mut world,
        UnitId(2),
        TeamId(2),
        Vec2::new(40.5, 40.5),
        crate::catalog::UnitKind::Swarmer,
        unit_spec(crate::catalog::UnitKind::Swarmer).speed,
    );
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(1)),
        1
    );
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(2)),
        1
    );

    world.get_mut::<SimPosition>(alien).unwrap().current = Vec2::new(50.5, 40.5);
    refresh_visibility(&mut world, &map);
    let team_one_after_alien_move = world.resource::<VisibilityMap>().team_revision(TeamId(1));
    assert_eq!(
        team_one_after_alien_move, 1,
        "alien-only vision churn must not invalidate the Team-1 fog payload"
    );
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(2)),
        2
    );
    assert_eq!(world.resource::<VisibilityMap>().revision(), 2);

    reveal_for_team(&mut world, &map, TeamId(2), &[GridPos::new(5, 5)]);
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(1)),
        team_one_after_alien_move,
        "the wave director's immediate alien reveal is not a Team-1 redraw"
    );
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(2)),
        3
    );

    world.get_mut::<SimPosition>(human).unwrap().current = Vec2::new(21.5, 20.5);
    refresh_visibility(&mut world, &map);
    assert_eq!(
        world.resource::<VisibilityMap>().team_revision(TeamId(1)),
        2
    );
}

#[test]
fn reveal_clips_to_map_bounds() {
    let (mut world, map) = lone_unit_world(TeamId(1), GridPos::new(0, 0));
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);

    let visibility = world.resource::<VisibilityMap>();
    let vision = &visibility.teams[&TeamId(1)];
    assert!(
        vision.visible.iter().all(|cell| map.in_bounds(*cell)),
        "no out-of-bounds cell may enter the visible set"
    );
    assert!(vision.visible.contains(&GridPos::new(0, 0)));
    assert!(
        vision
            .visible
            .contains(&GridPos::new(VISION_RADIUS_CELLS, 0))
    );
    assert!(
        !vision
            .visible
            .contains(&GridPos::new(VISION_RADIUS_CELLS + 1, 0))
    );
    assert!(
        !vision
            .visible
            .contains(&GridPos::new(0, VISION_RADIUS_CELLS + 1))
    );
    assert!(!vision.visible.contains(&GridPos::new(-1, -1)));
}

/// The round boundary fills the four single-cell points: the tenth cell in
/// every straight direction stays visible and the eleventh stays hidden,
/// the outermost row is seven cells wide, the shape survives mirroring and
/// 90° turns, and the disk holds exactly 349 cells. The fixed count also
/// catches a cutoff that is slightly too wide.
#[test]
fn vision_circle_rounds_to_a_349_cell_disk_at_ten_cell_range() {
    // One cell of map margin on every side, so no part of the shape clips.
    let map = GridMap::new(23, 23);
    let origin = GridPos::new(11, 11);
    let visible = reveal_circle(&map, &[origin]);

    assert_eq!(visible.len(), 349, "the round disk holds exactly 349 cells");
    for (sx, sy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
        assert!(
            visible.contains(&GridPos::new(
                origin.x + sx * VISION_RADIUS_CELLS,
                origin.y + sy * VISION_RADIUS_CELLS,
            )),
            "the tenth cell is visible in every straight direction"
        );
        assert!(!visible.contains(&GridPos::new(
            origin.x + sx * (VISION_RADIUS_CELLS + 1),
            origin.y + sy * (VISION_RADIUS_CELLS + 1),
        )));
    }

    let shape: HashSet<(i32, i32)> = visible
        .iter()
        .map(|cell| (cell.x - origin.x, cell.y - origin.y))
        .collect();
    for edge_row in [-VISION_RADIUS_CELLS, VISION_RADIUS_CELLS] {
        let width = shape.iter().filter(|&&(_, dy)| dy == edge_row).count();
        assert_eq!(width, 7, "the outermost row must be seven cells wide");
    }
    for &(dx, dy) in &shape {
        assert!(shape.contains(&(-dx, dy)), "mirrored shapes must match");
        assert!(shape.contains(&(dx, -dy)), "mirrored shapes must match");
        assert!(shape.contains(&(dy, dx)), "90° turns must match");
    }
}

#[test]
fn construction_site_reveals_nothing_until_complete() {
    let mut world = World::new();
    let map = GridMap::new(MAP_WIDTH, MAP_HEIGHT);
    let footprint = Footprint::new(GridPos::new(60, 60), 4, 4);
    let entity = world
        .spawn((
            Building {
                id: crate::ids::BuildingId(1),
                team: TeamId(1),
                kind: BuildingKind::ResearchCenter,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: false,
                },
            },
            footprint,
        ))
        .id();
    world.insert_resource(VisibilityMap::default());

    refresh_visibility(&mut world, &map);

    assert!(!explored_by(&world, TeamId(1), footprint));
    assert!(!visible_to(&world, TeamId(2), footprint));
    assert_eq!(
        world.resource::<VisibilityMap>().revision,
        0,
        "an incomplete site reveals nothing, so nothing changed"
    );

    world
        .get_mut::<Building>(entity)
        .unwrap()
        .construction
        .complete = true;
    refresh_visibility(&mut world, &map);

    assert!(visible_to(&world, TeamId(1), footprint));
    assert_eq!(
        world
            .resource::<VisibilityMap>()
            .cell_state(TeamId(1), GridPos::new(73, 63)),
        CellVisibility::Visible,
        "every footprint cell is a reveal origin: the far corner reaches cells \
         the footprint center alone would not",
    );
}

#[test]
fn footprint_predicates_qualify_when_any_cell_qualifies() {
    let (mut world, map) = lone_unit_world(TeamId(1), GridPos::new(50, 50));
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);

    // Straddles the vision edge: only the near column of cells qualifies.
    let straddling = Footprint::new(GridPos::new(58, 50), 4, 4);
    assert!(visible_to(&world, TeamId(1), straddling));
    assert!(explored_by(&world, TeamId(1), straddling));

    // Nearest cell is 12 away from the unit cell — fully beyond reach.
    let beyond = Footprint::new(GridPos::new(62, 50), 4, 4);
    assert!(!visible_to(&world, TeamId(1), beyond));
    assert!(!explored_by(&world, TeamId(1), beyond));
}

#[test]
fn a_team_without_live_entities_sees_nothing_but_keeps_exploration() {
    let (mut world, map) = lone_unit_world(TeamId(1), GridPos::new(20, 20));
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), GridPos::new(20, 20)));

    let entity = single_unit_entity(&mut world);
    world.despawn(entity);
    refresh_visibility(&mut world, &map);

    assert!(!visible_to(&world, TeamId(1), GridPos::new(20, 20)));
    assert!(explored_by(&world, TeamId(1), GridPos::new(20, 20)));
}

#[test]
fn predicates_report_full_information_when_visibility_map_is_absent() {
    let (world, _map) = seeded();
    assert!(visible_to(&world, TeamId(1), GridPos::new(112, 46)));
    assert!(explored_by(
        &world,
        TeamId(1),
        Footprint::new(GridPos::new(102, 48), 4, 4)
    ));
}

#[test]
fn packed_cell_states_report_the_row_major_payload_and_revision() {
    let (mut world, map) = lone_unit_world(TeamId(1), GridPos::new(20, 20));
    world.insert_resource(VisibilityMap::default());
    refresh_visibility(&mut world, &map);
    let visibility = world.resource::<VisibilityMap>();

    let states = visibility.packed_cell_states(TeamId(1), map.width(), map.height());
    assert_eq!(states.len(), (MAP_WIDTH * MAP_HEIGHT) as usize);
    // Row-major indexing: (x, y) reads as y * width + x. The lone unit's
    // own cell is Visible; a far cell is Unexplored.
    assert_eq!(states[(20 * MAP_WIDTH + 20) as usize], 2);
    assert_eq!(states[(46 * MAP_WIDTH + 112) as usize], 0);
    assert!(visibility.revision() >= 1);

    // A team absent from the map reads as fully Unexplored.
    let enemy_states = visibility.packed_cell_states(TeamId(2), map.width(), map.height());
    assert!(enemy_states.iter().all(|&state| state == 0));
}

/// Review item: revealing from a building's edge cells only must cover
/// exactly the same union as revealing from every footprint cell — the
/// interior origins' circles are subsumed by the edge cells' circles. This
/// locks the equivalence the refresh optimization relies on.
#[test]
fn edge_cell_origins_reveal_the_same_union_as_every_cell() {
    let map = GridMap::new(64, 64);
    for (anchor, width, height) in [
        (GridPos::new(10, 10), 1_u8, 1_u8),
        (GridPos::new(20, 10), 2, 2),
        (GridPos::new(30, 10), 3, 3),
        (GridPos::new(40, 10), 4, 4),
        (GridPos::new(50, 10), 6, 4),
    ] {
        let footprint = Footprint::new(anchor, width, height);
        let from_all: HashSet<GridPos> = reveal_circle(&map, &footprint.cells());
        let from_edges: HashSet<GridPos> = reveal_circle(&map, &footprint.edge_cells());
        assert_eq!(
            from_all, from_edges,
            "edge origins must cover the same cells as all origins for {footprint:?}"
        );
    }
}

#[test]
fn a_destroyed_buildings_reveal_drops_on_the_next_refresh() {
    // The cached static union must rebuild when the completed-building set
    // shrinks — a lingering signature would keep a dead wall's circle
    // visible forever.
    let mut world = World::new();
    let map = GridMap::new(64, 64);
    let anchor = GridPos::new(30, 30);
    let footprint = Footprint::new(anchor, 1, 1);
    let entity = world
        .spawn((
            Building {
                id: crate::ids::BuildingId(1),
                team: TeamId(1),
                kind: BuildingKind::Wall,
                construction: ConstructionState {
                    progress_seconds: 0.0,
                    complete: true,
                },
            },
            footprint,
        ))
        .id();
    world.insert_resource(VisibilityMap::default());
    let near_wall = GridPos::new(30 + VISION_RADIUS_CELLS - 1, 30);

    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), near_wall));
    // Unchanged refresh: the cache returns the same static union.
    refresh_visibility(&mut world, &map);
    assert!(visible_to(&world, TeamId(1), near_wall));

    world.despawn(entity);
    refresh_visibility(&mut world, &map);
    assert!(
        !visible_to(&world, TeamId(1), near_wall),
        "a despawned building must not keep revealing"
    );
    assert!(
        explored_by(&world, TeamId(1), near_wall),
        "explored state still retains the dead wall's reveal"
    );
}
