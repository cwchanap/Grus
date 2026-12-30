//! Helpers shared by the sibling `tests.rs` modules: a helper two or more
//! of them would otherwise copy. Compiled only under `cfg(test)`.

use bevy::prelude::{Entity, World};

use crate::buildings::BuildingIndex;
use crate::fixture::starting_wall_interior;
use crate::ids::BuildingId;
use crate::map::{Footprint, GridMap, GridPos};

/// A walkable 1×1 cell well inside the city interior whose whole perimeter
/// is walkable interior ground.
pub(crate) fn open_interior_site(map: &GridMap) -> GridPos {
    let interior = starting_wall_interior();
    for y in (interior.anchor.y + 10)..(interior.anchor.y + i32::from(interior.height) - 10) {
        for x in (interior.anchor.x + 10)..(interior.anchor.x + i32::from(interior.width) - 10) {
            let cell = GridPos::new(x, y);
            let perimeter = Footprint::new(cell, 1, 1).perimeter_cells();
            if map.is_walkable(cell)
                && perimeter
                    .iter()
                    .all(|candidate| map.is_walkable(*candidate) && interior.contains(*candidate))
            {
                return cell;
            }
        }
    }
    panic!("no open interior site");
}

/// The building whose footprint anchors at `cell`.
pub(crate) fn building_at_cell(world: &World, cell: GridPos) -> (BuildingId, Entity) {
    let index = world.resource::<BuildingIndex>();
    for (id, entity) in index.iter() {
        if world
            .get::<Footprint>(*entity)
            .is_some_and(|footprint| footprint.anchor == cell)
        {
            return (*id, *entity);
        }
    }
    panic!("no building at {cell:?}");
}
