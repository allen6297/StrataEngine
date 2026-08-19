//! Strata engine root module.

const std = @import("std");

pub const ecs = @import("ecs.zig");
pub const math = @import("math.zig");
pub const scene = @import("scene.zig");
pub const platform = @import("platform.zig");
pub const app = @import("app.zig");
pub const assets = @import("assets.zig");
pub const physics = @import("physics.zig");
pub const input = @import("input.zig");
pub const character = @import("character.zig");
pub const audio = @import("audio.zig");
pub const render3d = @import("render3d.zig");
pub const text = @import("text.zig");
pub const animation = @import("animation.zig");
pub const tilemap = @import("tilemap.zig");
pub const render = @import("render.zig");
pub const ui = @import("ui.zig");
pub const scripting = @import("scripting.zig");
pub const pack = @import("pack.zig");
pub const script = @import("script.zig");

pub const Entity = ecs.Entity;
pub const World = ecs.World;
pub const CommandBuffer = scene.CommandBuffer;
pub const Hierarchy = scene.Hierarchy;
pub const Node = scene.Node;
pub const Transform2D = scene.Transform2D;
pub const Transform3D = scene.Transform3D;

test {
    std.testing.refAllDecls(@This());
}
