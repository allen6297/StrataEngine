//! Entity storage: generational handles and sparse-set component pools.

const std = @import("std");

pub const entity = @import("ecs/entity.zig");
pub const pool = @import("ecs/pool.zig");
pub const world = @import("ecs/world.zig");

pub const Entity = entity.Entity;
pub const Entities = entity.Entities;
pub const SparseSet = pool.SparseSet;
pub const Pool = pool.Pool;
pub const World = world.World;
pub const View = world.View;

test {
    std.testing.refAllDecls(@This());
}
