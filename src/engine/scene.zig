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
pub const load = loader.load;
pub const loadSource = loader.loadSource;
pub const save = loader.save;

pub const Transform2D = transform.Transform2D;
pub const Transform3D = transform.Transform3D;
pub const propagate2D = transform.propagate2D;
pub const propagate3D = transform.propagate3D;
pub const propagateAll = transform.propagateAll;

test {
    std.testing.refAllDecls(@This());
}
