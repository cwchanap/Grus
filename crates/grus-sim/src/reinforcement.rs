//! City-wide Wall/Gate reinforcement (GRUS-45): one Scrap purchase
//! toughens every Team 1 Wall and Gate at once. Nothing runs over time, so
//! the whole state is a step number and the command applies it immediately —
//! the same check → pay → apply shape as Analyze. A missing resource reads
//! as step 0, which keeps the benchmark and session-free tests at step-0
//! health.

use bevy::prelude::{Resource, World};

use crate::buildings::Building;
use crate::catalog::{REINFORCEMENT_MAX_STEP, health_at_step, reinforcement_cost, repairable};
use crate::combat::Health;
use crate::commands::{CommandResult, RejectReason};
use crate::economy::try_spend;
use crate::ids::TeamId;

/// The whole city's bought reinforcement step (0 = none). Dropped with the
/// match by `clear_match_world`; a missing resource reads as step 0.
#[derive(Debug, Default, Resource)]
pub struct Reinforcement {
    pub step: u32,
}

/// The one neutral-default reinforcement accessor: a world without
/// `Reinforcement` reads step 0.
pub fn reinforcement_step(world: &World) -> u32 {
    world
        .get_resource::<Reinforcement>()
        .map_or(0, |state| state.step)
}

/// Applies an accepted `Reinforce`: the Team-1 issuer gate, then the
/// past-the-last gate, then one atomic `try_spend` of the next step's
/// price before the step is banked and every Team 1 Wall and Gate is
/// rescaled in place — `current = current × new max ÷ old max`, floored, so
/// damage keeps its share and only an undamaged piece ends up full. A
/// rejection anywhere deducts nothing and moves nothing.
pub(crate) fn apply_reinforce(world: &mut World, issuer: TeamId) -> CommandResult {
    let mut result = CommandResult::default();
    if issuer != TeamId(1) {
        result.reject = Some(RejectReason::Locked);
        return result;
    }
    let next = reinforcement_step(world).saturating_add(1);
    if next > REINFORCEMENT_MAX_STEP {
        result.reject = Some(RejectReason::Locked);
        return result;
    }
    if !try_spend(world, issuer, reinforcement_cost(next)) {
        result.reject = Some(RejectReason::InsufficientResources);
        return result;
    }

    // One mutable pass: each piece scales from its own old max, so
    // repeated steps compose and a piece placed mid-life keeps its share.
    let mut pieces = world.query_filtered::<(&mut Health, &Building), ()>();
    for (mut health, building) in pieces.iter_mut(world) {
        if building.team != TeamId(1) || !repairable(building.kind) {
            continue;
        }
        let current = health.current;
        let old_max = health.max;
        health.max = health_at_step(building.kind, next);
        health.current = ((u64::from(current) * u64::from(health.max)) / u64::from(old_max)) as u32;
    }
    world
        .get_resource_or_insert_with(Reinforcement::default)
        .step = next;
    result
}

#[cfg(test)]
mod tests;
