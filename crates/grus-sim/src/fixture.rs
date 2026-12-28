use bevy::prelude::{Entity, Or, With, World};

use crate::buildings::{Building, BuildingIndex, ConstructionState, spawn_completed_building};
use crate::catalog::{
    BuildingKind, ResourceKind, UnitKind, building_spec, resource_amount, unit_spec,
};
use crate::combat::{CombatEventTotal, CombatEvents, Health, LostGates};
use crate::commands::{
    PlayerCommand, UnitCommand, UnitCommandKind, UnitIndex, apply_player_command, sorted_unit_ids,
    spawn_unit,
};
use crate::economy::{
    Carry, Dropoff, GatherProgress, ResourceIndex, ResourceSource, ResourceStockpile, TeamEconomy,
    WorkerTask, spawn_resource_source,
};
use crate::heat::HeatState;
use crate::ids::{BuildingId, IdAllocator, ResourceId, TeamId, UnitId};
use crate::map::{Footprint, GridMap, GridPos};
use crate::movement::{SIM_STEP_SECONDS, Unit};
use crate::reinforcement::Reinforcement;
use crate::research::ResearchState;
use crate::session::MatchSession;
use crate::underground::Underground;
use crate::visibility::VisibilityMap;
use crate::waves::{WaveState, step_waves, wave_deadline};

/// The authored battlefield's cell dimensions — the single size source for
/// the `GridMap`, fog packing, minimap and every derived layout coordinate.
pub const MAP_WIDTH: i32 = 256;
pub const MAP_HEIGHT: i32 = 192;

/// Authored human starting layout: Research Center anchor, four worker
/// spawn cells, Barracks/Depot build anchors, and six safe resource ids.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct TeamStart {
    pub team: TeamId,
    pub research_center_anchor: GridPos,
    pub workers: [GridPos; 4],
    pub barracks_anchor: GridPos,
    pub depot_anchor: GridPos,
    pub safe_sources: [ResourceId; 6],
}

/// One authored finite resource node with a deterministic `ResourceId`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ResourceSpawn {
    pub id: ResourceId,
    pub kind: ResourceKind,
    pub cell: GridPos,
    pub amount: u32,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum EntryZone {
    North,
    East,
    South,
    West,
}

impl EntryZone {
    /// The authored map-edge anchor this zone spawns from — single-sourced
    /// in `ENTRY_ZONES`, so the director, bridge snapshot, and fixtures all
    /// share the one lookup.
    pub fn anchor(self) -> GridPos {
        ENTRY_ZONES
            .iter()
            .find(|(zone, _)| *zone == self)
            .map(|(_, anchor)| *anchor)
            .expect("every EntryZone has an authored anchor")
    }
}

/// The single authored blocker table for the battlefield — sparse ruins
/// around the central city, each pair a rectangle's minimum and INCLUSIVE
/// maximum cell. `MapFixture::battlefield` loops exactly this data through
/// `GridMap::set_blocked_rect`, and the Godot bridge hands the same
/// rectangles to the presentation layer: nothing may copy the coordinates.
/// Every rect stays clear of the central construction/gather ring, the
/// N/E/S/W access lanes, authored occupants, the benchmark staging region
/// and the future 100×100 wall perimeter; one rect sits inside the default
/// city framing so the smoke blocked-destination probe always has a
/// clickable ruin.
pub const RUINS: &[(GridPos, GridPos)] = &[
    // North band, west and east of the northern access lane.
    (GridPos::new(52, 16), GridPos::new(55, 19)),
    (GridPos::new(96, 12), GridPos::new(99, 15)),
    (GridPos::new(150, 14), GridPos::new(153, 17)),
    (GridPos::new(205, 18), GridPos::new(208, 21)),
    // West strip, clear of the western access lane.
    (GridPos::new(24, 52), GridPos::new(27, 55)),
    (GridPos::new(30, 140), GridPos::new(33, 143)),
    // Inside the default city framing west of the benchmark fortress.
    (GridPos::new(105, 84), GridPos::new(108, 87)),
    // East strip, clear of the eastern access lane.
    (GridPos::new(195, 55), GridPos::new(198, 58)),
    (GridPos::new(215, 140), GridPos::new(218, 143)),
    // South band, west and east of the southern access lane.
    (GridPos::new(48, 160), GridPos::new(51, 163)),
    (GridPos::new(86, 168), GridPos::new(89, 171)),
    (GridPos::new(175, 160), GridPos::new(178, 163)),
    // Interior ruin east of the fortress, beyond the default framing.
    (GridPos::new(160, 122), GridPos::new(163, 125)),
];

/// Authored alien entry anchors in the same order used for zone rotation —
/// the cardinal midpoints of the map edges, derived from `MAP_WIDTH` /
/// `MAP_HEIGHT` so a dimension flip moves them with the border. Valid cell
/// indices differ from the outer world bounds.
pub const ENTRY_ZONES: [(EntryZone, GridPos); 4] = [
    (EntryZone::North, GridPos::new(MAP_WIDTH / 2, 0)),
    (EntryZone::East, GridPos::new(MAP_WIDTH - 1, MAP_HEIGHT / 2)),
    (
        EntryZone::South,
        GridPos::new(MAP_WIDTH / 2, MAP_HEIGHT - 1),
    ),
    (EntryZone::West, GridPos::new(0, MAP_HEIGHT / 2)),
];

/// The human start's Research Center anchor — the one coordinate the whole
/// authored city layout is placed against: `team_starts` reads it, the
/// benchmark fortress below derives every wall, gate, rally cell and
/// building anchor from it through `core_cell`, and the resource table
/// places its safe ring and ID-14 scout at fixed offsets from it, so the
/// workload follows the start if the anchor ever moves. Derived from the
/// map midpoint so the 4×4 footprint centers on it: (W/2−2, H/2−2).
const HUMAN_RESEARCH_CENTER_ANCHOR: GridPos = GridPos::new(MAP_WIDTH / 2 - 2, MAP_HEIGHT / 2 - 2);

/// A city cell `dx`/`dy` cells from the Research Center anchor.
const fn core_cell(dx: i32, dy: i32) -> GridPos {
    GridPos::new(
        HUMAN_RESEARCH_CENTER_ANCHOR.x + dx,
        HUMAN_RESEARCH_CENTER_ANCHOR.y + dy,
    )
}

/// Side length, in cells, of the completed starting-city wall boundary.
pub(crate) const STARTING_WALL_SIDE_LENGTH: i32 = 100;

/// The higher midpoint cell of the 4×4 Research Center footprint: the
/// footprint spans anchor..anchor+3 per axis, so its two middle cells are
/// anchor+1 and anchor+2, and the wall derives its center from the higher.
fn research_center_midpoint_cell() -> GridPos {
    GridPos::new(
        HUMAN_RESEARCH_CENTER_ANCHOR.x + 2,
        HUMAN_RESEARCH_CENTER_ANCHOR.y + 2,
    )
}

/// The starting wall's [`Footprint`]: the 98×98 interior inset one cell
/// from the 100×100 boundary derived from the Research Center footprint
/// midpoint — each axis spans midpoint−50..=midpoint+49 inclusive, so
/// `perimeter_cells()` on this interior walks exactly that boundary.
pub(crate) fn starting_wall_interior() -> Footprint {
    let center = research_center_midpoint_cell();
    let half = STARTING_WALL_SIDE_LENGTH / 2;
    let side = (STARTING_WALL_SIDE_LENGTH - 2) as u8;
    Footprint::new(
        GridPos::new(center.x - half + 1, center.y - half + 1),
        side,
        side,
    )
}

/// The full starting-city square: the 98×98 wall interior plus the one-cell
/// ring the Wall/Gate perimeter occupies, derived from
/// [`starting_wall_interior`] so it follows the anchored layout.
pub fn starting_city_area() -> Footprint {
    let interior = starting_wall_interior();
    Footprint::new(
        GridPos::new(interior.anchor.x - 1, interior.anchor.y - 1),
        interior.width + 2,
        interior.height + 2,
    )
}

/// The four starting-wall Gates: the higher midpoint cell of each boundary
/// side, facing an entry lane — north/south share the center column,
/// east/west share the center row. Order is north, south, west, east.
pub(crate) fn starting_wall_gates() -> [GridPos; 4] {
    let center = research_center_midpoint_cell();
    let half = STARTING_WALL_SIDE_LENGTH / 2;
    let far = half - 1;
    [
        GridPos::new(center.x, center.y - half),
        GridPos::new(center.x, center.y + far),
        GridPos::new(center.x - half, center.y),
        GridPos::new(center.x + far, center.y),
    ]
}

/// One authored resource row: the node's `amount` is its kind's catalogue
/// base scaled by `tier` — the safe ring is ×1, the twelve inner expansion
/// deposits ×2 and the four exterior clusters ×3 on the larger map.
const fn resource(id: u32, kind: ResourceKind, cell: GridPos, tier: u32) -> ResourceSpawn {
    ResourceSpawn {
        id: ResourceId(id),
        kind,
        cell,
        amount: resource_amount(kind) * tier,
    }
}

/// The complete authored finite-resource table — the only
/// resource-position source in the codebase. IDs stay deterministic and
/// contiguous 1–30; safe ring members (IDs 1–6, see
/// `TeamStart::safe_sources`) and the ID-14 northwest scout sit at fixed
/// `core_cell` offsets. IDs 7–18 are the inner expansion deposits at 2×
/// amounts — all strictly inside the future 100×100 wall interior, with
/// the east cluster compressed inward from its Phase-A offsets so no cell
/// reaches the x=177 boundary — and IDs 19–30 are four exterior
/// Food/Scrap/Coal clusters at 3× amounts, one trio per cardinal approach
/// and clear of the mid-side access lanes.
pub const RESOURCES: &[ResourceSpawn] = &[
    // Safe ring around the human Research Center.
    resource(1, ResourceKind::Food, core_cell(-4, -4), 1),
    resource(2, ResourceKind::Food, core_cell(7, -4), 1),
    resource(3, ResourceKind::Scrap, core_cell(-6, 6), 1),
    resource(4, ResourceKind::Scrap, core_cell(9, 6), 1),
    resource(5, ResourceKind::Scrap, core_cell(2, 9), 1),
    resource(6, ResourceKind::Coal, core_cell(2, -5), 1),
    // Eastern expansion deposits inside the future wall.
    resource(7, ResourceKind::Food, GridPos::new(150, 90), 2),
    resource(8, ResourceKind::Food, GridPos::new(162, 90), 2),
    resource(9, ResourceKind::Scrap, GridPos::new(148, 100), 2),
    resource(10, ResourceKind::Scrap, GridPos::new(166, 100), 2),
    resource(11, ResourceKind::Scrap, GridPos::new(157, 105), 2),
    resource(12, ResourceKind::Coal, GridPos::new(157, 86), 2),
    // Northwest expansion cluster; ID 14 is the initially unexplored scout
    // at its preserved core-relative offset.
    resource(13, ResourceKind::Coal, GridPos::new(109, 64), 2),
    resource(14, ResourceKind::Scrap, core_cell(-19, -28), 2),
    resource(15, ResourceKind::Scrap, GridPos::new(111, 66), 2),
    // Southeast expansion cluster.
    resource(16, ResourceKind::Coal, GridPos::new(146, 127), 2),
    resource(17, ResourceKind::Scrap, GridPos::new(148, 125), 2),
    resource(18, ResourceKind::Scrap, GridPos::new(144, 125), 2),
    // Exterior clusters beyond the future wall — one Food/Scrap/Coal
    // trio each, north/east/south/west of the city.
    resource(19, ResourceKind::Food, GridPos::new(108, 34), 3),
    resource(20, ResourceKind::Scrap, GridPos::new(114, 38), 3),
    resource(21, ResourceKind::Coal, GridPos::new(104, 40), 3),
    resource(22, ResourceKind::Food, GridPos::new(196, 112), 3),
    resource(23, ResourceKind::Scrap, GridPos::new(204, 116), 3),
    resource(24, ResourceKind::Coal, GridPos::new(192, 120), 3),
    resource(25, ResourceKind::Food, GridPos::new(104, 158), 3),
    resource(26, ResourceKind::Scrap, GridPos::new(112, 162), 3),
    resource(27, ResourceKind::Coal, GridPos::new(100, 166), 3),
    resource(28, ResourceKind::Food, GridPos::new(52, 110), 3),
    resource(29, ResourceKind::Scrap, GridPos::new(60, 116), 3),
    resource(30, ResourceKind::Coal, GridPos::new(48, 120), 3),
];

#[derive(Clone, Debug)]
pub struct MapFixture {
    pub map: GridMap,
    /// Authored finite resource nodes for the skirmish seed.
    pub resources: Vec<ResourceSpawn>,
}

impl MapFixture {
    /// The single authored human start anchors the central city: its
    /// (W/2−2, H/2−2) 4×4 footprint centers on the map midpoint, its four
    /// workers occupy free diagonal-corner cells, and its Barracks/Depot
    /// anchors hug the safe ring — all placed as `core_cell` offsets so the
    /// city follows the anchor. Aliens enter through `ENTRY_ZONES` instead.
    pub fn team_starts() -> [TeamStart; 1] {
        [TeamStart {
            team: TeamId(1),
            research_center_anchor: HUMAN_RESEARCH_CENTER_ANCHOR,
            workers: [
                core_cell(-1, -1),
                core_cell(-1, 4),
                core_cell(4, -1),
                core_cell(4, 4),
            ],
            barracks_anchor: core_cell(-4, 0),
            depot_anchor: core_cell(1, 5),
            safe_sources: [
                ResourceId(1),
                ResourceId(2),
                ResourceId(3),
                ResourceId(4),
                ResourceId(5),
                ResourceId(6),
            ],
        }]
    }

    pub fn battlefield() -> Self {
        let mut map = GridMap::new(MAP_WIDTH, MAP_HEIGHT);

        // The authored ruins are the only static blockers.
        for &(min, max) in RUINS {
            map.set_blocked_rect(min, max);
        }

        Self {
            map,
            resources: RESOURCES.to_vec(),
        }
    }

    /// The `TeamStart` row for a team. Panics for ids outside the authored
    /// table — an unknown team is a fixture bug, never a silent borrow of
    /// the human start.
    fn team_start(team: TeamId) -> TeamStart {
        Self::team_starts()
            .into_iter()
            .find(|start| start.team == team)
            .unwrap_or_else(|| panic!("no authored TeamStart row for {team:?}"))
    }

    /// The authored Barracks anchor of one team's base layout (3×3
    /// footprint), read from the `TeamStart` table.
    pub fn barracks_anchor(team: TeamId) -> GridPos {
        Self::team_start(team).barracks_anchor
    }

    /// The authored safe Depot anchor of one team's base layout (2×2
    /// footprint), read from the `TeamStart` table.
    pub fn depot_anchor(team: TeamId) -> GridPos {
        Self::team_start(team).depot_anchor
    }

    /// The authored safe (starting) source ids of one team, read from the
    /// `TeamStart` table — explicit membership, never a side inference.
    pub fn safe_source_ids(team: TeamId) -> [ResourceId; 6] {
        Self::team_start(team).safe_sources
    }
}

/// The pure simulation survival seed — the bare base every other seed
/// builds on: one completed human Research Center
/// (4×4 Footprint + `Dropoff` from birth), four Workers with fresh worker
/// components, one starting stockpile (200 Food / 300 Scrap / 150 Coal /
/// 0 Crystals), the wave clock, authored finite resource sources, and
/// `UnitIndex`/`BuildingIndex` `IdAllocator` counters above authored ids.
/// Every starting entity flows through the production constructors. The
/// normal match seed is [`seed_survival`], which adds the starting wall
/// ring on top of this bare base.
pub fn seed_skirmish(world: &mut World, map: &mut GridMap, fixture: &MapFixture) {
    let starts = MapFixture::team_starts();
    let mut economy = TeamEconomy::default();
    economy.insert_team(
        TeamId(1),
        ResourceStockpile {
            food: 200,
            scrap: 300,
            coal: 150,
            crystals: 0,
        },
    );
    world.insert_resource(economy);
    world.insert_resource(WaveState::default());
    world.insert_resource(HeatState::default());
    world.insert_resource(ResearchState::default());
    world.insert_resource(Underground::default());

    let mut unit_counter: u32 = 0;
    let research_center_health = building_spec(BuildingKind::ResearchCenter).max_health;
    for (index, start) in starts.into_iter().enumerate() {
        let building_id = BuildingId(index as u32 + 1);
        let footprint = Footprint::new(start.research_center_anchor, 4, 4);
        for cell in footprint.cells() {
            map.set_blocked(cell, true);
        }
        let entity = world
            .spawn((
                Building {
                    id: building_id,
                    team: start.team,
                    kind: BuildingKind::ResearchCenter,
                    construction: ConstructionState {
                        progress_seconds: 0.0,
                        complete: true,
                    },
                },
                footprint,
                Dropoff { team: start.team },
                Health {
                    current: research_center_health,
                    max: research_center_health,
                },
            ))
            .id();
        let mut buildings = world.get_resource_or_insert_with(BuildingIndex::default);
        buildings.insert(building_id, entity);

        for cell in start.workers {
            unit_counter += 1;
            let worker = spawn_unit(
                world,
                UnitId(unit_counter),
                start.team,
                map.cell_center(cell),
                UnitKind::Worker,
                unit_spec(UnitKind::Worker).speed,
            );
            world.entity_mut(worker).insert((
                Carry::Empty,
                GatherProgress::default(),
                WorkerTask::Idle,
            ));
        }
    }

    // Authored finite sources (deterministic IDs from the RESOURCES table)
    // block their cells and register in the resource index.
    for resource in &fixture.resources {
        spawn_resource_source(
            world,
            map,
            resource.id,
            resource.kind,
            resource.cell,
            resource.amount,
        );
    }

    // The resource allocator starts above the highest authored id in the
    // fixture actually being seeded — never a fixed constant.
    let next_resource = fixture
        .resources
        .iter()
        .map(|resource| resource.id.0)
        .max()
        .map_or(1, |max_id| max_id + 1);
    world.insert_resource(IdAllocator::new(unit_counter + 1, 2, next_resource));
}

/// Seeds one completed Team 1 Wall/Gate ring around `interior`: walking
/// `interior.perimeter_cells()` row-major (each corner once) and spawning
/// each cell through [`spawn_completed_building`] — Gate where the cell is
/// in `gates`, Wall elsewhere. Occupancy, IDs, indexing and completion all
/// come from that shared helper, so the survival ring and the benchmark
/// fortress differ only in their interior footprint and gate list.
pub(crate) fn seed_wall_ring(
    world: &mut World,
    map: &mut GridMap,
    interior: Footprint,
    gates: &[GridPos],
) {
    for cell in interior.perimeter_cells() {
        let kind = if gates.contains(&cell) {
            BuildingKind::Gate
        } else {
            BuildingKind::Wall
        };
        spawn_completed_building(world, map, TeamId(1), kind, cell);
    }
}

/// The normal match seed: the bare [`seed_skirmish`] base followed by the
/// completed starting wall ring. The Research Center keeps ID 1, the ring
/// takes IDs 2..=397 row-major, and the next paid building gets ID 398.
pub fn seed_survival(world: &mut World, map: &mut GridMap, fixture: &MapFixture) {
    seed_skirmish(world, map, fixture);
    seed_wall_ring(world, map, starting_wall_interior(), &starting_wall_gates());
}

/// The authoritative census the survival seed authors: the one Research
/// Center plus every starting-wall segment on the ring's perimeter.
pub fn survival_building_count() -> usize {
    1 + starting_wall_interior().perimeter_cells().len()
}

/// The seed's inverse and every reset path's one shared clear: all
/// gameplay entities (units, buildings, resource sources) despawn and all
/// match-scoped resources die — indices, economy, id allocation, fog,
/// combat/session transients, waves, heat, research, the underground and
/// the session itself. Absent state reads as neutral defaults until a
/// reseed inserts fresh ones: no `Underground` reads as depth zero, no
/// `HeatState` as full efficiency, no `MatchSession` as Playing (the
/// benchmark contract). Bridge-owned transients (command queue, feedback)
/// are not the sim's to clear.
pub fn clear_match_world(world: &mut World) {
    let stale: Vec<Entity> = world
        .query_filtered::<Entity, Or<(With<Unit>, With<Building>, With<ResourceSource>)>>()
        .iter(world)
        .collect();
    for entity in stale {
        let _ = world.despawn(entity);
    }
    world.remove_resource::<UnitIndex>();
    world.remove_resource::<BuildingIndex>();
    world.remove_resource::<ResourceIndex>();
    world.remove_resource::<TeamEconomy>();
    world.remove_resource::<IdAllocator>();
    // Visibility dies with the match: every seed path re-inserts a fresh
    // fogged map.
    world.remove_resource::<VisibilityMap>();
    // Combat/session transients die with the match: the benchmark restarts
    // session-free (missing session = Playing), the normal reset re-inserts
    // Start.
    world.remove_resource::<CombatEvents>();
    world.remove_resource::<CombatEventTotal>();
    world.remove_resource::<LostGates>();
    world.remove_resource::<WaveState>();
    // Heat dies with the match: a stale supply/demand between clear and
    // reseed would read wrong, while absence reads neutral full efficiency.
    world.remove_resource::<HeatState>();
    // Research dies with the match too: absence reads zero points until the
    // reseed inserts a fresh state — a restart can never carry progress.
    world.remove_resource::<ResearchState>();
    // The underground dies with the match the same way: absence reads depth
    // zero until the shared seed reseeds the empty default.
    world.remove_resource::<Underground>();
    // The city reinforcement dies with the match the same way: absence
    // reads step 0 until a new match buys its own.
    world.remove_resource::<Reinforcement>();
    world.remove_resource::<MatchSession>();
}

const BENCHMARK_REINFORCEMENTS: usize = 46;
const BENCHMARK_WAVE: u64 = 100;

const BENCHMARK_WALL_MIN: GridPos = core_cell(-10, -9);
const BENCHMARK_WALL_MAX: GridPos = core_cell(15, 14);

const BENCHMARK_GATES: [GridPos; 4] = [
    core_cell(2, -9),
    core_cell(2, 14),
    core_cell(-10, 2),
    core_cell(15, 2),
];

/// Human defenders rally inside the fortress while the shared wave
/// director sends aliens toward the central Research Center.
const BENCHMARK_RALLY_CELLS: [GridPos; 4] = [
    core_cell(2, -8),
    core_cell(2, 13),
    core_cell(-9, 2),
    core_cell(14, 2),
];

const BENCHMARK_COAL: u32 = 400;

const BENCHMARK_GUN_ANCHORS: [GridPos; 24] = [
    core_cell(-9, -8),
    core_cell(-5, -8),
    core_cell(-1, -8),
    core_cell(5, -8),
    core_cell(9, -8),
    core_cell(11, -8),
    core_cell(13, -8),
    core_cell(-9, 12),
    core_cell(-5, 12),
    core_cell(-1, 12),
    core_cell(3, 12),
    core_cell(7, 12),
    core_cell(9, 12),
    core_cell(11, 12),
    core_cell(13, 12),
    core_cell(-9, -6),
    core_cell(-9, -4),
    core_cell(-9, 0),
    core_cell(-9, 4),
    core_cell(13, -6),
    core_cell(13, -4),
    core_cell(13, 0),
    core_cell(13, 4),
    core_cell(13, 10),
];

const BENCHMARK_FLAME_ANCHORS: [GridPos; 10] = [
    core_cell(-7, -8),
    core_cell(-3, -8),
    core_cell(3, -8),
    core_cell(7, -8),
    core_cell(-7, 12),
    core_cell(5, 12),
    core_cell(-9, -2),
    core_cell(-9, 7),
    core_cell(13, -2),
    core_cell(13, 7),
];

const BENCHMARK_LANCE_ANCHORS: [GridPos; 6] = [
    core_cell(-7, -5),
    core_cell(0, -5),
    core_cell(10, -5),
    core_cell(-2, 10),
    core_cell(-6, 3),
    core_cell(11, -1),
];

const BENCHMARK_FURNACE_ANCHORS: [GridPos; 9] = [
    core_cell(-7, 8),
    core_cell(-5, 9),
    core_cell(-2, 8),
    core_cell(0, 9),
    core_cell(1, 7),
    core_cell(5, 7),
    core_cell(6, 9),
    core_cell(9, 8),
    core_cell(11, 9),
];

/// The benchmark fortress ring's interior footprint, derived separately
/// from its authored min/max bounds: inset one cell from the ring, so
/// `perimeter_cells()` walks exactly the `MIN..=MAX` boundary row-major.
fn benchmark_wall_interior() -> Footprint {
    Footprint::new(
        GridPos::new(BENCHMARK_WALL_MIN.x + 1, BENCHMARK_WALL_MIN.y + 1),
        (BENCHMARK_WALL_MAX.x - BENCHMARK_WALL_MIN.x - 1) as u8,
        (BENCHMARK_WALL_MAX.y - BENCHMARK_WALL_MIN.y - 1) as u8,
    )
}

/// The authoritative census the benchmark fortress seeds: the one human
/// Research Center plus the ring walls, gates, towers and furnaces. The
/// Godot runner reads this through the bridge rather than copying a count.
pub fn benchmark_building_count() -> usize {
    1 + benchmark_wall_interior().perimeter_cells().len()
        + BENCHMARK_GUN_ANCHORS.len()
        + BENCHMARK_FLAME_ANCHORS.len()
        + BENCHMARK_LANCE_ANCHORS.len()
        + BENCHMARK_FURNACE_ANCHORS.len()
}

/// Authors the benchmark fortress through the shared completed-building
/// helper: the closed Wall/Gate ring, the 24/10/6 tower mix, the nine Coal
/// Furnaces and the benchmark-only Coal stockpile. Split out so tests can
/// run the interior staging scan on the same post-fortress map the runtime
/// consumes — the scan must see every blocked footprint it has to skip.
fn seed_benchmark_fortress(world: &mut World, map: &mut GridMap) {
    seed_wall_ring(world, map, benchmark_wall_interior(), &BENCHMARK_GATES);
    for (kind, anchors) in [
        (BuildingKind::GunTurret, BENCHMARK_GUN_ANCHORS.as_slice()),
        (BuildingKind::FlameTower, BENCHMARK_FLAME_ANCHORS.as_slice()),
        (
            BuildingKind::CrystalLance,
            BENCHMARK_LANCE_ANCHORS.as_slice(),
        ),
        (
            BuildingKind::CoalFurnace,
            BENCHMARK_FURNACE_ANCHORS.as_slice(),
        ),
    ] {
        for &anchor in anchors {
            spawn_completed_building(world, map, TeamId(1), kind, anchor);
        }
    }
    world
        .resource_mut::<TeamEconomy>()
        .0
        .get_mut(&TeamId(1))
        .expect("the seeded human economy")
        .stockpile
        .coal = BENCHMARK_COAL;
}

/// Extends the seeded survival fixture to 50 human defenders and 150 live
/// aliens inside a completed benchmark fortress. Human reinforcements use
/// the shared unit constructor and ordinary AttackMove dispatcher; aliens
/// come from `step_waves` itself. The benchmark remains session-free, as
/// the absent MatchSession means Playing.
pub fn extend_with_benchmark_workload(world: &mut World, map: &mut GridMap) {
    seed_benchmark_fortress(world, map);

    let workers = sorted_unit_ids(world, TeamId(1), |unit| unit.kind == UnitKind::Worker);
    for (worker, source) in workers
        .into_iter()
        .zip(MapFixture::safe_source_ids(TeamId(1)))
    {
        accept(
            world,
            map,
            PlayerCommand::Gather {
                issuer: TeamId(1),
                workers: vec![worker],
                source,
            },
        );
    }

    let mut cells = benchmark_staging_cells(map).into_iter();
    for kind in [UnitKind::Guard, UnitKind::Rifleman] {
        for _ in 0..BENCHMARK_REINFORCEMENTS / 2 {
            let cell = cells.next().expect("benchmark staging capacity");
            let unit_id = world.resource_mut::<IdAllocator>().allocate_unit();
            let unit = spawn_unit(
                world,
                unit_id,
                TeamId(1),
                map.cell_center(cell),
                kind,
                unit_spec(kind).speed,
            );
            // Same post-spawn bundle production gives every trained unit,
            // so the benchmark measures the real archetype layout.
            world.entity_mut(unit).insert((
                Carry::Empty,
                GatherProgress::default(),
                WorkerTask::Idle,
            ));
        }
    }

    let defenders = sorted_unit_ids(world, TeamId(1), |unit| unit.kind != UnitKind::Worker);
    let squad_size = defenders.len().div_ceil(BENCHMARK_RALLY_CELLS.len());
    for (squad, rally) in defenders.chunks(squad_size).zip(BENCHMARK_RALLY_CELLS) {
        accept(
            world,
            map,
            PlayerCommand::Units(UnitCommand {
                issuer: TeamId(1),
                units: squad.to_vec(),
                kind: UnitCommandKind::AttackMove {
                    target: map.cell_center(rally),
                },
            }),
        );
    }

    world.insert_resource(WaveState {
        elapsed: wave_deadline(BENCHMARK_WAVE),
        next_wave: BENCHMARK_WAVE,
    });
    step_waves(world, map, SIM_STEP_SECONDS);
}

/// Applies one deterministic setup command and panics unless it was fully
/// accepted (no top-level reject, no rejected units).
fn accept(world: &mut World, map: &mut GridMap, command: PlayerCommand) {
    let result = apply_player_command(world, map, command);
    assert!(
        result.reject.is_none() && result.rejected_units.is_empty(),
        "benchmark setup command rejected: {result:?}"
    );
}

/// Reinforcements stage inside the fortress on deterministic row-major
/// cells, clear of the human start and authored deposits.
fn benchmark_staging_cells(map: &GridMap) -> Vec<GridPos> {
    let start = MapFixture::team_starts()[0];
    let mut cells = Vec::with_capacity(BENCHMARK_REINFORCEMENTS);
    'scan: for y in (BENCHMARK_WALL_MIN.y + 1)..BENCHMARK_WALL_MAX.y {
        for x in (BENCHMARK_WALL_MIN.x + 1)..BENCHMARK_WALL_MAX.x {
            let cell = GridPos::new(x, y);
            if map.is_walkable(cell) && !start.workers.contains(&cell) {
                cells.push(cell);
                if cells.len() == BENCHMARK_REINFORCEMENTS {
                    break 'scan;
                }
            }
        }
    }
    assert_eq!(
        cells.len(),
        BENCHMARK_REINFORCEMENTS,
        "the fortress interior lost walkable cells"
    );
    cells
}

#[cfg(test)]
mod tests;
