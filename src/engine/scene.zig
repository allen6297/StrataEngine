//! Scene tree: the shared hierarchy and the transform components over it.

const std = @import("std");

pub const hierarchy = @import("scene/hierarchy.zig");
pub const transform = @import("scene/transform.zig");
pub const command_buffer = @import("scene/command_buffer.zig");
pub const value = @import("scene/value.zig");
pub const registry = @import("scene/registry.zig");
pub const path = @import("scene/path.zig");
pub const format = @import("scene/format.zig");
pub const loader = @import("scene/loader.zig");
pub const instance = @import("scene/instance.zig");

pub const Node = hierarchy.Node;
pub const Hierarchy = hierarchy.Hierarchy;
pub const max_depth = hierarchy.max_depth;
pub const CommandBuffer = command_buffer.CommandBuffer;
pub const Value = value.Value;
pub const Registry = registry.Registry;
pub const NodeType = registry.NodeType;
pub const Name = path.Name;
pub const PathMap = path.PathMap;
pub const Document = format.Document;
pub const Scene = loader.Scene;
pub const InstanceOf = instance.InstanceOf;
pub const load = loader.load;
pub const loadSource = loader.loadSource;
pub const save = loader.save;

pub const Transform2D = transform.Transform2D;
pub const Transform3D = transform.Transform3D;
pub const propagate2D = transform.propagate2D;
pub const propagate3D = transform.propagate3D;
pub const propagateAll = transform.propagateAll;

/// The components and node types the engine ships with.
///
/// Everything registered here becomes loadable, saveable, and inspectable for
/// free. The list is short because the engine is: transforms are what exists
/// so far, and it grows as the renderer and physics land.
pub const builtin_registry: Registry = .init(
    .{
        Transform2D,
        Transform3D,
        @import("render.zig").ColorRect,
        @import("render.zig").Sprite2D,
        @import("render.zig").Camera2DNode,
        @import("script.zig").Script,
        @import("physics.zig").RigidBody2D,
        @import("physics.zig").CollisionShape2D,
        @import("character.zig").CharacterBody2D,
        @import("audio.zig").AudioStreamPlayer,
        @import("render3d.zig").MeshInstance3D,
        @import("render3d.zig").Camera3DNode,
        @import("render.zig").Label,
        @import("render.zig").AnimatedSprite2D,
        @import("animation.zig").Tween2D,
        @import("tilemap.zig").TileMap,
        @import("ui.zig").Control,
        @import("ui.zig").Panel,
        @import("ui.zig").TextureRect,
        @import("ui.zig").VBoxContainer,
        @import("ui.zig").HBoxContainer,
        @import("ui.zig").Button,
    },
    &.{
        .{ .name = "Node", .components = &.{} },
        .{ .name = "Node2D", .components = &.{"transform2d"} },
        .{ .name = "Node3D", .components = &.{"transform3d"} },
        .{ .name = "ColorRect", .components = &.{ "transform2d", "colorrect" } },
        .{ .name = "Sprite2D", .components = &.{ "transform2d", "sprite2d" } },
        .{ .name = "Camera2D", .components = &.{ "transform2d", "camera2d" } },
        .{ .name = "AudioStreamPlayer", .components = &.{"audioplayer"} },
        .{ .name = "MeshInstance3D", .components = &.{ "transform3d", "mesh3d" } },
        .{ .name = "Camera3D", .components = &.{ "transform3d", "camera3d" } },
        .{ .name = "Label", .components = &.{ "transform2d", "label" } },
        .{ .name = "AnimatedSprite2D", .components = &.{ "transform2d", "animatedsprite2d" } },
        // A static body by default: a tile map that collides is the common
        // case, and one that does not simply lists no solid tiles.
        .{ .name = "TileMap", .components = &.{ "transform2d", "tilemap", "rigidbody2d" } },
        // Body and shape together, because a body with no extent does nothing
        // and splitting them would make the common case two steps. A compound
        // body adds further shapes as child nodes.
        .{ .name = "RigidBody2D", .components = &.{ "transform2d", "rigidbody2d", "collisionshape2d" } },
        .{ .name = "CollisionShape2D", .components = &.{ "transform2d", "collisionshape2d" } },
        .{ .name = "CharacterBody2D", .components = &.{ "transform2d", "rigidbody2d", "collisionshape2d", "character2d" } },
        // UI. No `transform2d` anywhere here: a control is positioned by
        // anchors against its parent's rectangle, not by a transform.
        .{ .name = "Control", .components = &.{"control"} },
        .{ .name = "Panel", .components = &.{ "control", "panel" } },
        .{ .name = "TextureRect", .components = &.{ "control", "texturerect" } },
        // `Label` is already taken by the world-space one, which is a
        // different thing: it follows a node through the camera rather than
        // sitting in a laid-out rectangle. Same component, two placements.
        .{ .name = "UILabel", .components = &.{ "control", "label" } },
        // Containers are controls that place their children, so the bundle is
        // the base plus the stacking rule. Two node types rather than one with
        // an axis, because a bundle cannot set a field and both would
        // otherwise be the same node under different names.
        .{ .name = "VBoxContainer", .components = &.{ "control", "vbox" } },
        .{ .name = "HBoxContainer", .components = &.{ "control", "hbox" } },
        // The label is in the bundle because a button without a caption is the
        // unusual case, and a separate child node for every button's text is a
        // lot of tree for what is one thing on screen. Its alignment is left to
        // the author: `Label` already owns that question, and a node type
        // cannot answer it — a bundle names components, it cannot set fields.
        .{ .name = "Button", .components = &.{ "control", "button", "label" } },
    },
);

test {
    std.testing.refAllDecls(@This());
}

test "the builtin registry resolves its own node types" {
    const testing = std.testing;
    try testing.expect(builtin_registry.component("transform2d") != null);
    try testing.expect(builtin_registry.component("transform3d") != null);
    try testing.expectEqual(@as(usize, 1), builtin_registry.nodeType("Node2D").?.components.len);
    try testing.expectEqual(@as(usize, 0), builtin_registry.nodeType("Node").?.components.len);
}
