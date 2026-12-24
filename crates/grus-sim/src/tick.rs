//! The canonical fixed-step tick: one function both the runtime bridge and
//! the integration tests call, so the executed order and the tested order
//! cannot drift. `crates/grus-sim/tests/system_order.rs` proves the sequence
//! itself by calling `step_tick`.

use bevy::prelude::World;

use crate::buildings::{step_construction, step_worker_sweep};
use crate::map::GridMap;
use crate::waves::step_waves_tick;
use crate::{
    refresh_visibility, step_combat, step_economy, step_heat, step_movement, step_production,
    step_research, step_underground,
};

/// Advances the simulation one fixed tick in the authoritative order:
/// **waves → underground → heat → combat → movement → economy →
/// construction → worker sweep → production → research → visibility**. A room
/// completing in the underground step contributes to this same tick's heat
/// supply (a Geothermal Tap) and research rate (a Lab), so the consumers below
/// see the current totals; heat computed here scales this same tick's
/// turret cooldowns, production progress and research gain; this tick's
/// movement arrivals are visible to economy and construction; a
/// construction completed here (population capacity, producer queues) is
/// visible to production; the whole-second worker sweep runs right after
/// construction so a newly placed rebuilt Gate or newly assigned builder
/// advances only on a later tick; research runs after combat so a lethal hit
/// on the Research Center settles Defeat before the same tick's passive gain
/// could finish; the closing visibility refresh is what presentation and
/// the next tick's command validation consume.
pub fn step_tick(world: &mut World, map: &mut GridMap, seconds: f32) {
    let sweep_due = step_waves_tick(world, map, seconds);
    step_underground(world, seconds);
    step_heat(world, seconds);
    step_combat(world, map, seconds);
    step_movement(world, map, seconds);
    step_economy(world, map, seconds);
    step_construction(world, map, seconds);
    if sweep_due {
        step_worker_sweep(world, map);
    }
    step_production(world, map, seconds);
    step_research(world, seconds);
    refresh_visibility(world, map);
}
