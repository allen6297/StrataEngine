//! 2D and 3D transform components and the propagation pass over the hierarchy.
//!
//! The two transform types are separate components over one shared hierarchy.
//! Propagation is one generic pass instantiated per type; both walk the same
//! depth buckets and probe their own pool, which sparse sets make O(1).
//!
//! A node whose parent has no transform of the same type is treated as a root
//! for that type. Parenting a 2D node under a 3D one is therefore meaningless
//! rather than ill-defined — the editor is where that gets disallowed.

const std = @import("std");

const ecs = @import("../ecs.zig");
const math = @import("../math.zig");
const hierarchy = @import("hierarchy.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Node = hierarchy.Node;
const Hierarchy = hierarchy.Hierarchy;

pub const Transform2D = struct {
    /// `world` is recomputed by propagation every frame, so serialising it
    /// would write noise into the scene file that changes on every save.
    pub const skip_fields = .{"world"};

    position: math.Vec2 = .{},
    rotation: f32 = 0,
    scale: math.Vec2 = .one,
    /// Model-to-world, written by `propagate2D`. Treat as read-only elsewhere;
    /// it is stale until the next propagation.
    world: math.Affine2D = .identity,

    pub fn local(t: Transform2D) math.Affine2D {
        return .fromTRS(t.position, t.rotation, t.scale);
    }
};

pub const Transform3D = struct {
    /// See `Transform2D.skip_fields`.
    pub const skip_fields = .{"world"};

    position: math.Vec3 = .{},
    rotation: math.Quat = .identity,
    scale: math.Vec3 = .one,
    /// Model-to-world, written by `propagate3D`. Treat as read-only elsewhere;
    /// it is stale until the next propagation.
    world: math.Affine3D = .identity,

    pub fn local(t: Transform3D) math.Affine3D {
        return .fromTRS(t.position, t.rotation, t.scale);
    }
};

/// Recomputes every world transform, level by level.
///
/// Correctness rests on one invariant: an entity writes only its own world
/// transform and reads only its parent's, which was finalized in the previous
/// level. That is what makes the order within a level irrelevant, and what
/// will let each level be split across threads unchanged.
fn propagate(comptime T: type, tree: *const Hierarchy, world: *World) void {
    const levels = tree.levelCount();
    var depth: u8 = 0;
    while (depth < levels) : (depth += 1) {
        for (tree.level(depth)) |e| {
            const t = world.get(T, e) orelse continue;
            const local = t.local();
            const parent = world.get(Node, e).?.parent;

            t.world = if (parent == .none)
                local
            else if (world.get(T, parent)) |parent_transform|
                parent_transform.world.mul(local)
            else
                local;
        }
    }
}

pub fn propagate2D(tree: *const Hierarchy, world: *World) void {
    propagate(Transform2D, tree, world);
}

pub fn propagate3D(tree: *const Hierarchy, world: *World) void {
    propagate(Transform3D, tree, world);
}

/// Refreshes the depth index if needed, then propagates both transform types.
pub fn propagateAll(
    tree: *Hierarchy,
    world: *World,
    gpa: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    try tree.refresh(world, gpa);
    propagate2D(tree, world);
    propagate3D(tree, world);
}

const testing = std.testing;
const eps = 1e-5;

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn node2d(self: *Fixture, parent: Entity, t: Transform2D) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        _ = try self.world.add(e, t);
        return e;
    }

    fn node3d(self: *Fixture, parent: Entity, t: Transform3D) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        _ = try self.world.add(e, t);
        return e;
    }

    fn run(self: *Fixture) !void {
        try propagateAll(&self.tree, &self.world, self.gpa);
    }

    fn world2d(self: *Fixture, e: Entity) math.Affine2D {
        return self.world.get(Transform2D, e).?.world;
    }

    fn world3d(self: *Fixture, e: Entity) math.Affine3D {
        return self.world.get(Transform3D, e).?.world;
    }
};

test "a root's world transform is its local transform" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node2d(.none, .{ .position = .init(4, 5), .rotation = 0.3, .scale = .init(2, 2) });
    try f.run();

    const t = f.world.get(Transform2D, e).?;
    try testing.expect(f.world2d(e).approxEql(t.local(), eps));
}

test "2D children compose with their parent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node2d(.none, .{ .position = .init(10, 0), .rotation = std.math.pi / 2.0 });
    const child = try f.node2d(root, .{ .position = .init(5, 0) });
    try f.run();

    // The child sits 5 along the parent's local +x, which the quarter turn
    // points at world +y.
    try testing.expect(f.world2d(child).origin.approxEql(.init(10, 5), eps));
}

test "2D transforms compose down an arbitrary chain" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node2d(.none, .{ .position = .init(1, 2), .rotation = 0.4, .scale = .init(2, 2) });
    const b = try f.node2d(a, .{ .position = .init(-3, 1), .rotation = -0.9, .scale = .init(0.5, 1.5) });
    const c = try f.node2d(b, .{ .position = .init(0, 7), .rotation = 1.7, .scale = .init(3, 0.25) });
    try f.run();

    const expected = f.world.get(Transform2D, a).?.local()
        .mul(f.world.get(Transform2D, b).?.local())
        .mul(f.world.get(Transform2D, c).?.local());
    try testing.expect(f.world2d(c).approxEql(expected, 1e-4));
}

test "3D transforms compose down an arbitrary chain" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node3d(.none, .{
        .position = .init(1, 2, 3),
        .rotation = .fromAxisAngle(.init(0, 1, 0), 0.7),
        .scale = .init(2, 2, 2),
    });
    const b = try f.node3d(a, .{
        .position = .init(-1, 0, 4),
        .rotation = .fromAxisAngle(.init(1, 0, 1), -1.1),
    });
    const c = try f.node3d(b, .{
        .position = .init(0, 6, 0),
        .rotation = .fromAxisAngle(.init(0, 0, 1), 2.2),
        .scale = .init(0.5, 0.5, 0.5),
    });
    try f.run();

    const expected = f.world.get(Transform3D, a).?.local()
        .mul(f.world.get(Transform3D, b).?.local())
        .mul(f.world.get(Transform3D, c).?.local());
    try testing.expect(f.world3d(c).approxEql(expected, 1e-4));
}

test "reparenting changes the world transform on the next pass" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node2d(.none, .{ .position = .init(100, 0) });
    const b = try f.node2d(.none, .{ .position = .init(0, 50) });
    const child = try f.node2d(a, .{ .position = .init(1, 1) });

    try f.run();
    try testing.expect(f.world2d(child).origin.approxEql(.init(101, 1), eps));

    try f.tree.setParent(&f.world, child, b);
    try f.run();
    try testing.expect(f.world2d(child).origin.approxEql(.init(1, 51), eps));
}

test "deep chains stay correct at every level" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Each link steps one further along +x, so depth n sits at x == n+1.
    var chain: [16]Entity = undefined;
    chain[0] = try f.node2d(.none, .{ .position = .init(1, 0) });
    for (1..chain.len) |i| chain[i] = try f.node2d(chain[i - 1], .{ .position = .init(1, 0) });
    try f.run();

    for (chain, 1..) |e, step| {
        try testing.expect(f.world2d(e).origin.approxEql(.init(@floatFromInt(step), 0), eps));
    }
}

test "2D and 3D transforms are independent over one hierarchy" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root3d = try f.node3d(.none, .{ .position = .init(0, 0, 9) });

    // A 2D node under a 3D parent: the parent has no Transform2D, so the child
    // is a root as far as 2D propagation is concerned.
    const child2d = try f.node2d(root3d, .{ .position = .init(3, 4) });
    try f.run();

    try testing.expect(f.world2d(child2d).origin.approxEql(.init(3, 4), eps));
    try testing.expect(f.world3d(root3d).origin.approxEql(.init(0, 0, 9), eps));
    try testing.expect(!f.world.has(Transform2D, root3d));
    try testing.expect(!f.world.has(Transform3D, child2d));
}

test "nodes without any transform are skipped" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const plain = try f.world.create();
    try f.tree.addRoot(&f.world, plain);
    const child = try f.node2d(plain, .{ .position = .init(7, 7) });
    try f.run();

    // The bare node contributes no transform, so the child stands alone.
    try testing.expect(f.world2d(child).origin.approxEql(.init(7, 7), eps));
}

test "propagation is idempotent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node2d(.none, .{ .position = .init(2, 3), .rotation = 0.8, .scale = .init(1.5, 2) });
    const child = try f.node2d(root, .{ .position = .init(-1, 4), .rotation = -0.2 });

    try f.run();
    const once = f.world2d(child);
    try f.run();
    try f.run();
    try testing.expect(f.world2d(child).approxEql(once, eps));
}

test "a wide sibling set all resolves against the same parent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node2d(.none, .{ .position = .init(0, 100) });
    var kids: [50]Entity = undefined;
    for (&kids, 0..) |*slot, i| {
        slot.* = try f.node2d(root, .{ .position = .init(@floatFromInt(i), 0) });
    }
    try f.run();

    for (kids, 0..) |e, i| {
        try testing.expect(f.world2d(e).origin.approxEql(.init(@floatFromInt(i), 100), eps));
    }
}
