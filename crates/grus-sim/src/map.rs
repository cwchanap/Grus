use std::collections::{HashMap, HashSet};

use bevy::math::Vec2;
use bevy::prelude::{Component, Resource};
use pathfinding::prelude::{astar, build_path, dijkstra_partial};

use crate::ids::TeamId;

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct GridPos {
    pub x: i32,
    pub y: i32,
}

impl GridPos {
    pub const fn new(x: i32, y: i32) -> Self {
        Self { x, y }
    }
}

/// One spatial rectangle contract shared by buildings and 1×1 resource
/// sources. `anchor` is the inclusive top-left cell.
#[derive(Clone, Copy, Component, Debug, Eq, PartialEq)]
pub struct Footprint {
    pub anchor: GridPos,
    pub width: u8,
    pub height: u8,
}

impl Footprint {
    pub const fn new(anchor: GridPos, width: u8, height: u8) -> Self {
        Self {
            anchor,
            width,
            height,
        }
    }

    /// All covered cells, row-major from the anchor.
    pub fn cells(&self) -> Vec<GridPos> {
        let mut cells = Vec::with_capacity(self.width as usize * self.height as usize);
        for dy in 0..i32::from(self.height) {
            for dx in 0..i32::from(self.width) {
                cells.push(GridPos::new(self.anchor.x + dx, self.anchor.y + dy));
            }
        }
        cells
    }

    /// The boundary cells of the footprint (at least one face on the
    /// rectangle edge), row-major. For any per-cell radius ≥ 1, revealing
    /// from edge cells covers exactly the same union as revealing from
    /// every cell: an interior origin's circle is always subsumed by the
    /// edge origins' circles, so dilating from a solid rectangle only needs
    /// its boundary.
    pub fn edge_cells(&self) -> Vec<GridPos> {
        let mut cells = Vec::new();
        let last_x = i32::from(self.width) - 1;
        let last_y = i32::from(self.height) - 1;
        for dy in 0..=last_y {
            for dx in 0..=last_x {
                if dx == 0 || dy == 0 || dx == last_x || dy == last_y {
                    cells.push(GridPos::new(self.anchor.x + dx, self.anchor.y + dy));
                }
            }
        }
        cells
    }

    /// Geometric center in world coordinates: `anchor + half the footprint`
    /// in each axis. For 1×1 footprints this equals the anchor's cell center.
    pub fn center(&self) -> Vec2 {
        Vec2::new(
            self.anchor.x as f32 + f32::from(self.width) / 2.0,
            self.anchor.y as f32 + f32::from(self.height) / 2.0,
        )
    }

    /// Nearest point of the footprint rectangle to `point` in world
    /// coordinates; a point inside the rectangle is its own closest point.
    /// The combat range metric against buildings — `center()` is never the
    /// melee building range metric.
    pub fn closest_point(&self, point: Vec2) -> Vec2 {
        let min_x = self.anchor.x as f32;
        let max_x = (self.anchor.x + i32::from(self.width)) as f32;
        let min_y = self.anchor.y as f32;
        let max_y = (self.anchor.y + i32::from(self.height)) as f32;
        Vec2::new(point.x.clamp(min_x, max_x), point.y.clamp(min_y, max_y))
    }

    /// The ring of cells immediately surrounding the footprint, row-major.
    /// Never contains a footprint cell and never scans a wider ring.
    pub fn perimeter_cells(&self) -> Vec<GridPos> {
        let min_x = self.anchor.x - 1;
        let max_x = self.anchor.x + i32::from(self.width);
        let min_y = self.anchor.y - 1;
        let max_y = self.anchor.y + i32::from(self.height);
        let mut cells = Vec::new();
        for y in min_y..=max_y {
            for x in min_x..=max_x {
                if x > min_x && x < max_x && y > min_y && y < max_y {
                    continue;
                }
                cells.push(GridPos::new(x, y));
            }
        }
        cells
    }

    /// True when `cell` is on the immediate perimeter of the footprint.
    pub fn is_immediately_adjacent(&self, cell: GridPos) -> bool {
        !self.contains(cell)
            && cell.x >= self.anchor.x - 1
            && cell.x <= self.anchor.x + i32::from(self.width)
            && cell.y >= self.anchor.y - 1
            && cell.y <= self.anchor.y + i32::from(self.height)
    }

    /// True when `cell` lies inside the inclusive rectangle.
    pub(crate) fn contains(&self, cell: GridPos) -> bool {
        cell.x >= self.anchor.x
            && cell.x < self.anchor.x + i32::from(self.width)
            && cell.y >= self.anchor.y
            && cell.y < self.anchor.y + i32::from(self.height)
    }
}

#[derive(Debug, Resource)]
pub struct GridMap {
    width: i32,
    height: i32,
    blocked: HashSet<GridPos>,
    gates: HashSet<GridPos>,
    revision: u64,
    /// Test-only count of `find_path` invocations, used by performance
    /// regressions to prove A* is not re-run every simulation step. Absent in
    /// non-test builds.
    #[cfg(test)]
    path_calls: std::sync::atomic::AtomicU64,
    /// Test-only count of expanded search nodes across `find_path` and
    /// `reachable_until`, used to prove a slot probe does not exhaust a
    /// component while waiting for an isolated lower-ranked candidate. Absent
    /// in non-test builds.
    #[cfg(test)]
    path_nodes: std::sync::atomic::AtomicU64,
}

impl Clone for GridMap {
    fn clone(&self) -> Self {
        Self {
            width: self.width,
            height: self.height,
            blocked: self.blocked.clone(),
            gates: self.gates.clone(),
            revision: self.revision,
            #[cfg(test)]
            path_calls: std::sync::atomic::AtomicU64::new(
                self.path_calls.load(std::sync::atomic::Ordering::Relaxed),
            ),
            #[cfg(test)]
            path_nodes: std::sync::atomic::AtomicU64::new(
                self.path_nodes.load(std::sync::atomic::Ordering::Relaxed),
            ),
        }
    }
}

impl GridMap {
    pub fn new(width: i32, height: i32) -> Self {
        assert!(width > 0 && height > 0);
        Self {
            width,
            height,
            blocked: HashSet::new(),
            gates: HashSet::new(),
            revision: 0,
            #[cfg(test)]
            path_calls: std::sync::atomic::AtomicU64::new(0),
            #[cfg(test)]
            path_nodes: std::sync::atomic::AtomicU64::new(0),
        }
    }

    pub const fn width(&self) -> i32 {
        self.width
    }

    pub const fn height(&self) -> i32 {
        self.height
    }

    pub const fn revision(&self) -> u64 {
        self.revision
    }

    /// Number of times `find_path` has been invoked on this map. Test-only.
    #[cfg(test)]
    pub fn path_call_count(&self) -> u64 {
        self.path_calls.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Number of search nodes expanded by `find_path`/`reachable_until` on
    /// this map. Test-only.
    #[cfg(test)]
    pub fn path_node_count(&self) -> u64 {
        self.path_nodes.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub fn in_bounds(&self, pos: GridPos) -> bool {
        pos.x >= 0 && pos.y >= 0 && pos.x < self.width && pos.y < self.height
    }

    pub fn is_walkable(&self, pos: GridPos) -> bool {
        self.in_bounds(pos) && !self.blocked.contains(&pos)
    }

    pub fn is_gate(&self, pos: GridPos) -> bool {
        self.gates.contains(&pos)
    }

    pub fn is_traversable_for(&self, team: TeamId, pos: GridPos) -> bool {
        self.is_walkable(pos) || (team == TeamId(1) && self.gates.contains(&pos))
    }

    pub fn set_blocked(&mut self, pos: GridPos, blocked: bool) -> bool {
        if !self.in_bounds(pos) {
            return false;
        }

        let changed = if blocked {
            self.blocked.insert(pos)
        } else {
            self.gates.remove(&pos);
            self.blocked.remove(&pos)
        };
        if changed {
            self.revision = self.revision.wrapping_add(1);
        }
        changed
    }

    /// Claims a free cell for a Gate site and records its human-only passage.
    pub fn set_gate(&mut self, pos: GridPos) -> bool {
        if !self.is_walkable(pos) {
            return false;
        }

        self.blocked.insert(pos);
        self.gates.insert(pos);
        self.revision = self.revision.wrapping_add(1);
        true
    }

    pub fn set_blocked_rect(&mut self, min: GridPos, max_inclusive: GridPos) {
        let min_x = min.x.min(max_inclusive.x);
        let max_x = min.x.max(max_inclusive.x);
        let min_y = min.y.min(max_inclusive.y);
        let max_y = min.y.max(max_inclusive.y);

        for y in min_y..=max_y {
            for x in min_x..=max_x {
                self.set_blocked(GridPos::new(x, y), true);
            }
        }
    }

    pub fn world_to_cell(&self, world: Vec2) -> GridPos {
        GridPos::new(world.x.floor() as i32, world.y.floor() as i32)
    }

    pub fn cell_center(&self, cell: GridPos) -> Vec2 {
        Vec2::new(cell.x as f32 + 0.5, cell.y as f32 + 0.5)
    }

    pub fn find_path(&self, team: TeamId, start: GridPos, goal: GridPos) -> Option<Vec<GridPos>> {
        self.find_path_within(team, start, goal, None)
    }

    /// `find_path` restricted to `area`: when `Some`, start, goal and every
    /// expanded neighbour must lie inside the footprint (a bounds check).
    pub fn find_path_within(
        &self,
        team: TeamId,
        start: GridPos,
        goal: GridPos,
        area: Option<Footprint>,
    ) -> Option<Vec<GridPos>> {
        self.find_path_within_impl(team, start, goal, area, None)
    }

    /// `find_path` which returns the exhausted start component on failure.
    /// A* has no cost cutoff when the goal is unreachable, so the nodes it
    /// expands before returning `None` are exactly every cell reachable from
    /// `start` on this map revision.
    pub(crate) fn find_path_or_component(
        &self,
        team: TeamId,
        start: GridPos,
        goal: GridPos,
    ) -> Result<Vec<GridPos>, HashSet<GridPos>> {
        let mut explored = Vec::new();
        match self.find_path_within_impl(team, start, goal, None, Some(&mut explored)) {
            Some(path) => Ok(path),
            None => Err(explored.into_iter().collect()),
        }
    }

    fn find_path_within_impl(
        &self,
        team: TeamId,
        start: GridPos,
        goal: GridPos,
        area: Option<Footprint>,
        mut explored: Option<&mut Vec<GridPos>>,
    ) -> Option<Vec<GridPos>> {
        #[cfg(test)]
        self.path_calls
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);

        let allowed = |cell: GridPos| area.is_none_or(|area| area.contains(cell));
        if !self.is_traversable_for(team, start)
            || !self.is_walkable(goal)
            || !allowed(start)
            || !allowed(goal)
        {
            return None;
        }

        astar(
            &start,
            |pos| {
                #[cfg(test)]
                self.path_nodes
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if let Some(explored) = &mut explored {
                    explored.push(*pos);
                }
                [
                    GridPos::new(pos.x + 1, pos.y),
                    GridPos::new(pos.x - 1, pos.y),
                    GridPos::new(pos.x, pos.y + 1),
                    GridPos::new(pos.x, pos.y - 1),
                ]
                .into_iter()
                .filter(|candidate| {
                    allowed(*candidate) && self.is_traversable_for(team, *candidate)
                })
                .map(|candidate| (candidate, 1_u32))
                .collect::<Vec<_>>()
            },
            |pos| pos.x.abs_diff(goal.x) + pos.y.abs_diff(goal.y),
            |pos| *pos == goal,
        )
        .map(|(path, _)| path)
    }

    /// Flood-fill reachability from `start` over `team`-traversable cells:
    /// a single search answering every per-candidate "is a route possible"
    /// probe that callers would otherwise run as one A* each. `stop` ends
    /// the flood early when the caller has found enough; the returned map
    /// holds every cell examined before it fired (every node but `start`,
    /// which is always reachable) and feeds `flood_path`.
    pub fn reachable_until(
        &self,
        team: TeamId,
        start: GridPos,
        stop: impl FnMut(&GridPos) -> bool,
    ) -> HashMap<GridPos, (GridPos, u32)> {
        self.reachable_until_within(team, start, None, stop)
    }

    /// `reachable_until` restricted to `area`: when `Some`, the start and
    /// every expanded neighbour must lie inside the footprint.
    pub fn reachable_until_within(
        &self,
        team: TeamId,
        start: GridPos,
        area: Option<Footprint>,
        mut stop: impl FnMut(&GridPos) -> bool,
    ) -> HashMap<GridPos, (GridPos, u32)> {
        #[cfg(test)]
        self.path_calls
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);

        let allowed = |cell: GridPos| area.is_none_or(|area| area.contains(cell));
        if !self.is_traversable_for(team, start) || !allowed(start) {
            return HashMap::new();
        }

        dijkstra_partial(
            &start,
            |pos| {
                #[cfg(test)]
                self.path_nodes
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                [
                    GridPos::new(pos.x + 1, pos.y),
                    GridPos::new(pos.x - 1, pos.y),
                    GridPos::new(pos.x, pos.y + 1),
                    GridPos::new(pos.x, pos.y - 1),
                ]
                .into_iter()
                .filter(|candidate| {
                    allowed(*candidate) && self.is_traversable_for(team, *candidate)
                })
                .map(|candidate| (candidate, 1_u32))
                .collect::<Vec<_>>()
            },
            |pos| stop(pos),
        )
        .0
    }

    /// Flood-fill over every `team`-traversable cell reachable from `start`.
    pub fn reachable_from(&self, team: TeamId, start: GridPos) -> HashMap<GridPos, (GridPos, u32)> {
        self.reachable_until(team, start, |_| false)
    }

    /// Rebuilds a `start`→`goal` cell path from a `reachable_*` flood's
    /// parent map (`start` is not recorded in it). Returns `None` when
    /// `goal` is neither `start` itself nor a reached cell.
    pub fn flood_path(
        &self,
        start: GridPos,
        parents: &HashMap<GridPos, (GridPos, u32)>,
        goal: GridPos,
    ) -> Option<Vec<GridPos>> {
        (goal == start || parents.contains_key(&goal)).then(|| build_path(&goal, parents))
    }
}

/// A batch's reachability-component memo. Movement is 4-directional and
/// undirected, so a complete component proves every later start inside it is
/// confined to the same cells: a candidate outside it is unreachable and can
/// be skipped without a search.
/// Only complete components are stored: either an exhausted flood's parents or
/// the cells an unsuccessful A* proved reachable. The memo dies with the batch
/// and is invalidated by team or map revision, so no persistent per-unit or
/// per-tick cache appears.
#[derive(Debug, Default)]
pub(crate) struct ReachabilityCache {
    team: Option<TeamId>,
    revision: u64,
    components: Vec<HashSet<GridPos>>,
}

impl ReachabilityCache {
    pub(crate) fn component_for(
        &self,
        map: &GridMap,
        team: TeamId,
        start: GridPos,
    ) -> Option<&HashSet<GridPos>> {
        if self.team != Some(team) || self.revision != map.revision() {
            return None;
        }
        self.components
            .iter()
            .find(|component| component.contains(&start))
    }

    pub(crate) fn store(
        &mut self,
        map: &GridMap,
        team: TeamId,
        start: GridPos,
        parents: &HashMap<GridPos, (GridPos, u32)>,
    ) {
        let component = parents.keys().copied().collect();
        self.store_component(map, team, start, component);
    }

    pub(crate) fn store_component(
        &mut self,
        map: &GridMap,
        team: TeamId,
        start: GridPos,
        mut component: HashSet<GridPos>,
    ) {
        if self.team != Some(team) || self.revision != map.revision() {
            self.team = Some(team);
            self.revision = map.revision();
            self.components.clear();
        }
        if self
            .components
            .iter()
            .any(|component| component.contains(&start))
        {
            return;
        }
        component.insert(start);
        self.components.push(component);
    }
}

#[cfg(test)]
mod tests;
