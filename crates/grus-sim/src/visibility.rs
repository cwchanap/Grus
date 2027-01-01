//! Authoritative per-team visibility: the one fog-of-war contract shared by
//! combat, placement, gathering, and rendering. `refresh_visibility` is
//! the exclusive world step; `visible_to` and `explored_by` are the only
//! public knowledge predicates, `unit_counts_as_occupancy` and
//! `move_goal_counts_as_occupancy` carry the derived occupancy rules over
//! them, and the position rules fall back to full information when no
//! `VisibilityMap` exists. Geometry (reveal origins,
//! circle metric, center-vs-edge semantics) is resolved here and nowhere
//! else.

use std::collections::{HashMap, HashSet};

use bevy::prelude::{Resource, World};

use crate::buildings::Building;
use crate::catalog::VISION_RADIUS_CELLS;
use crate::ids::TeamId;
use crate::map::{Footprint, GridMap, GridPos};
use crate::movement::{SimPosition, Unit};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CellVisibility {
    Unexplored = 0,
    Explored = 1,
    Visible = 2,
}

#[derive(Debug, Default, Resource)]
pub struct VisibilityMap {
    teams: HashMap<TeamId, TeamVision>,
    revision: u64,
}

#[derive(Debug, Default)]
struct TeamVision {
    explored: HashSet<GridPos>,
    visible: HashSet<GridPos>,
    /// Change counter for this team's packed presentation state. The global
    /// revision still records any team's vision; consumers poll this narrower
    /// counter so other teams' movement does not redraw them.
    revision: u64,
    /// Cached reveal-circle union of this team's completed-building edge
    /// cells — walls and other static origins cost their circles once per
    /// building-set or map change (`static_signature`), not every tick.
    /// Units still re-reveal each refresh.
    static_visible: HashSet<GridPos>,
    /// (map revision, completed-building count, Σ building ids) the
    /// `static_visible` set was computed from. `None` forces a recompute.
    static_signature: Option<(u64, u64, u64)>,
}

/// What a knowledge predicate is checked against: a unit's single current
/// cell, or a building/resource footprint. The any-cell rule for footprints
/// lives in `any_cell`, so no consumer picks its own center-vs-edge rule.
#[derive(Clone, Copy, Debug)]
pub enum VisibilitySubject {
    Cell(GridPos),
    Footprint(Footprint),
}

impl From<GridPos> for VisibilitySubject {
    fn from(cell: GridPos) -> Self {
        Self::Cell(cell)
    }
}

impl From<Footprint> for VisibilitySubject {
    fn from(footprint: Footprint) -> Self {
        Self::Footprint(footprint)
    }
}

impl VisibilitySubject {
    /// True when any cell of the subject satisfies `f`.
    fn any_cell(&self, f: impl Fn(GridPos) -> bool) -> bool {
        match self {
            Self::Cell(cell) => f(*cell),
            Self::Footprint(footprint) => footprint.cells().into_iter().any(f),
        }
    }
}

impl VisibilityMap {
    /// Monotonic any-team change counter. Presentation consumers normally
    /// poll the narrower per-team counter instead.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// Change counter for one team's visible+explored state; absent teams
    /// have never changed. Presentation consumers use this for the team they
    /// actually draw instead of the any-team counter.
    pub fn team_revision(&self, team: TeamId) -> u64 {
        self.teams
            .get(&team)
            .map(|vision| vision.revision)
            .unwrap_or(0)
    }

    /// Row-major `width`×`height` cell states (0 Unexplored / 1 Explored /
    /// 2 Visible) for `team`. The HashSet→payload conversion lives here so
    /// the underlying representation stays replaceable; the bridge is the
    /// only caller.
    pub fn packed_cell_states(&self, team: TeamId, width: i32, height: i32) -> Vec<u8> {
        let mut states = vec![0_u8; (width * height) as usize];
        if let Some(vision) = self.teams.get(&team) {
            let index = |cell: &GridPos| (cell.y * width + cell.x) as usize;
            for cell in &vision.explored {
                states[index(cell)] = 1;
            }
            for cell in &vision.visible {
                states[index(cell)] = 2;
            }
        }
        states
    }

    /// Effective cell state for `team`; a team absent from the map has
    /// explored nothing. Test-only: consumers use the two predicates below.
    #[cfg(test)]
    fn cell_state(&self, team: TeamId, cell: GridPos) -> CellVisibility {
        let Some(vision) = self.teams.get(&team) else {
            return CellVisibility::Unexplored;
        };
        if vision.visible.contains(&cell) {
            CellVisibility::Visible
        } else if vision.explored.contains(&cell) {
            CellVisibility::Explored
        } else {
            CellVisibility::Unexplored
        }
    }

    pub(crate) fn subject_visible(&self, team: TeamId, subject: &VisibilitySubject) -> bool {
        self.teams
            .get(&team)
            .is_some_and(|vision| subject.any_cell(|cell| vision.visible.contains(&cell)))
    }

    fn subject_explored(&self, team: TeamId, subject: &VisibilitySubject) -> bool {
        self.teams
            .get(&team)
            .is_some_and(|vision| subject.any_cell(|cell| vision.explored.contains(&cell)))
    }
}

/// The unit/building/resource cell or footprint is currently seen by `team`.
/// True when no `VisibilityMap` exists — isolated pure-sim tests run with
/// full information.
pub fn visible_to(world: &World, team: TeamId, subject: impl Into<VisibilitySubject>) -> bool {
    match world.get_resource::<VisibilityMap>() {
        None => true,
        Some(visibility) => visibility.subject_visible(team, &subject.into()),
    }
}

/// The unit/building/resource has ever been seen by `team`: true when any
/// cell the subject **currently** occupies is in the retained explored set.
/// For static subjects (buildings, resources) that is plain "ever seen"; a
/// unit that has since moved onto never-explored ground is not explored
/// even if it was seen earlier. True when no `VisibilityMap` exists.
pub fn explored_by(world: &World, team: TeamId, subject: impl Into<VisibilitySubject>) -> bool {
    match world.get_resource::<VisibilityMap>() {
        None => true,
        Some(visibility) => visibility.subject_explored(team, &subject.into()),
    }
}

/// Grants `team` immediate vision around `origins` without recomputing the
/// map: unions one reveal circle into the team's current `visible` and
/// `explored` sets and bumps `revision` on change. The wave director calls
/// this for freshly spawned aliens — the end-of-tick refresh is the first
/// refresh that would otherwise observe the new origins, and same-tick
/// combat acquisition must not wait a tick to see them. No-op without a
/// `VisibilityMap`; the next `refresh_visibility` recomputes every team
/// from live origins anyway.
pub(crate) fn reveal_for_team(world: &mut World, map: &GridMap, team: TeamId, origins: &[GridPos]) {
    if origins.is_empty() {
        return;
    }
    let Some(mut visibility) = world.get_resource_mut::<VisibilityMap>() else {
        return;
    };
    let revealed = reveal_circle(map, origins);
    let vision = visibility.teams.entry(team).or_default();
    let visible_len = vision.visible.len();
    let explored_len = vision.explored.len();
    vision.visible.extend(revealed.iter().copied());
    vision.explored.extend(revealed);
    if vision.visible.len() != visible_len || vision.explored.len() != explored_len {
        vision.revision = vision.revision.wrapping_add(1);
        visibility.revision = visibility.revision.wrapping_add(1);
    }
}

/// Marks every in-bounds cell of `area` as Explored for `team` — never
/// Visible — and bumps the revisions only when the explored set changed.
/// `packed_cell_states` indexes its cells without a bounds check, so
/// out-of-bounds cells are dropped here. No-op without a `VisibilityMap`.
pub fn explore_area(world: &mut World, map: &GridMap, team: TeamId, area: Footprint) {
    let Some(mut visibility) = world.get_resource_mut::<VisibilityMap>() else {
        return;
    };
    let vision = visibility.teams.entry(team).or_default();
    let explored_before = vision.explored.len();
    vision
        .explored
        .extend(area.cells().into_iter().filter(|cell| map.in_bounds(*cell)));
    if vision.explored.len() != explored_before {
        vision.revision = vision.revision.wrapping_add(1);
        visibility.revision = visibility.revision.wrapping_add(1);
    }
}

/// Whether a unit of `unit_team` standing on `cell` counts as occupancy to
/// `issuer`: units the issuer owns always do; any other unit only while
/// that cell is currently visible. The one rule behind every
/// reservation/occupancy seed for a unit's position (Move and AttackMove
/// destinations, gather approach slots, drop-off routing, placement), so a
/// unit the issuer cannot see never surfaces as a reject — its collision
/// is resolved physically (separation/displacement) instead of leaking a
/// `Crowded`/`Unreachable`/`Occupied` oracle onto the feedback channel.
pub fn unit_counts_as_occupancy(
    world: &World,
    issuer: TeamId,
    unit_team: Option<TeamId>,
    cell: GridPos,
) -> bool {
    unit_team == Some(issuer) || visible_to(world, issuer, cell)
}

/// Whether a unit's live `MoveOrder` goal reserves its cell against
/// `issuer`: only the owner's own intent reserves. A route goal is private
/// order state — never something a foreign team can observe — so the goal
/// cell's visibility must not admit it: a hidden unit marching toward
/// currently visible ground would otherwise seed `Occupied`/`Crowded`
/// rejects that map its destination exactly. Own goals still reserve
/// normally; foreign collisions resolve physically on arrival.
pub fn move_goal_counts_as_occupancy(issuer: TeamId, unit_team: Option<TeamId>) -> bool {
    unit_team == Some(issuer)
}

/// The exclusive world-level visibility step. Recomputes each team's
/// current-visible set from live entities, unions it into explored state, and
/// increments `revision` only when some team's effective visibility or
/// exploration actually changed. Reveal origins: every living unit's current
/// cell and the boundary (edge) cells of each completed building's
/// footprint — an interior cell's circle is always subsumed by the edge
/// cells' circles, so the revealed union is identical for a fraction of
/// the origins; construction
/// sites reveal nothing. Never inserts a `VisibilityMap` — the caller opts in
/// by inserting one (normal runtime does this in `setup_fixture`, then calls
/// this once so the Start screen already has correct fog).
pub fn refresh_visibility(world: &mut World, map: &GridMap) {
    // Opt out before paying the origin-collection scan: worlds without a
    // VisibilityMap (focused pure-sim tests) run with full information and
    // must not collect origins they will never use.
    if !world.contains_resource::<VisibilityMap>() {
        return;
    }
    let mut origins: HashMap<TeamId, Vec<GridPos>> = HashMap::new();

    let mut units = world.query::<(&Unit, &SimPosition)>();
    for (unit, position) in units.iter(world) {
        origins
            .entry(unit.team)
            .or_default()
            .push(map.world_to_cell(position.current));
    }

    // Building origins are static between changes, so they collect into a
    // separate per-team map whose reveal union is cached on TeamVision;
    // the signature rebuilds it only when the completed-building set or
    // the map revision moves. A wall ring then adds edge cells to this
    // scan once, not a reveal circle per segment per tick.
    let mut building_origins: HashMap<TeamId, Vec<GridPos>> = HashMap::new();
    let mut completed_count = 0_u64;
    let mut id_sum = 0_u64;
    let mut buildings = world.query::<(&Building, &Footprint)>();
    for (building, footprint) in buildings.iter(world) {
        if building.construction.complete {
            completed_count += 1;
            id_sum = id_sum.wrapping_add(u64::from(building.id.0));
            building_origins
                .entry(building.team)
                .or_default()
                .extend(footprint.edge_cells());
        }
    }
    let static_signature = (map.revision(), completed_count, id_sum);

    let Some(mut visibility) = world.get_resource_mut::<VisibilityMap>() else {
        return;
    };

    // Recompute the distinct union of teams the map knows and teams with
    // live origins; a known team with no origins currently sees nothing
    // (explored retained). Per-team updates are independent, so iteration
    // order never affects the result.
    let teams: HashSet<TeamId> = visibility
        .teams
        .keys()
        .chain(origins.keys())
        .chain(building_origins.keys())
        .copied()
        .collect();
    let mut changed = false;
    for team in teams {
        let mut visible = reveal_circle(map, origins.get(&team).map_or(&[], |cells| cells));
        let vision = visibility.teams.entry(team).or_default();
        if vision.static_signature != Some(static_signature) {
            vision.static_visible =
                reveal_circle(map, building_origins.get(&team).map_or(&[], |cells| cells));
            vision.static_signature = Some(static_signature);
        }
        visible.extend(vision.static_visible.iter().copied());
        let mut team_changed = vision.visible != visible;
        let explored_before = vision.explored.len();
        vision.explored.extend(visible.iter().copied());
        team_changed |= vision.explored.len() != explored_before;
        // Move the fresh set in — never clone it back. Units march every
        // tick, so the visible set churns each refresh and a clone would
        // copy the whole set per team per tick.
        vision.visible = visible;
        if team_changed {
            vision.revision = vision.revision.wrapping_add(1);
            changed = true;
        }
    }
    if changed {
        visibility.revision = visibility.revision.wrapping_add(1);
    }
}

/// Whether `to`'s centre lies in vision range of `from`'s centre. The
/// whole-number rule `dx*dx + dy*dy <= r*(r+1)` reaches half a cell past
/// `VISION_RADIUS_CELLS`, so the boundary rounds outward instead of
/// leaving single-cell points on the tenth row. Shared by `reveal_circle`
/// and the fixture vision checks so every consumer agrees on the shape.
pub(crate) fn in_vision_range(from: GridPos, to: GridPos) -> bool {
    let dx = to.x - from.x;
    let dy = to.y - from.y;
    let radius = VISION_RADIUS_CELLS;
    dx * dx + dy * dy <= radius * (radius + 1)
}

/// Deterministic Euclidean circle reveal: every in-bounds cell whose centre
/// is in vision range of any origin's centre — `in_vision_range` rounds the
/// boundary outward half a cell, so the range stays `VISION_RADIUS_CELLS`
/// cells while the outermost row is seven cells wide. No occlusion, facing
/// cones, or alternative metrics.
fn reveal_circle(map: &GridMap, origins: &[GridPos]) -> HashSet<GridPos> {
    let mut visible = HashSet::new();
    for origin in origins {
        for dy in -VISION_RADIUS_CELLS..=VISION_RADIUS_CELLS {
            for dx in -VISION_RADIUS_CELLS..=VISION_RADIUS_CELLS {
                let cell = GridPos::new(origin.x + dx, origin.y + dy);
                if !in_vision_range(*origin, cell) || !map.in_bounds(cell) {
                    continue;
                }
                visible.insert(cell);
            }
        }
    }
    visible
}

#[cfg(test)]
mod tests;
