//! The frame.
//!
//! Every stage that mutates the world slots into one order, and the order is
//! the contract the rest of the engine is written against:
//!
//!     input -> systems/scripts -> command flush -> hierarchy refresh
//!           -> transform propagate -> render
//!
//! The flush has to land after all systems and before propagation. A reparent
//! queued by a script during the systems stage must be visible to the depth
//! index in the same frame; flush it later and every such change lags by a
//! frame, which is close to impossible to diagnose from the symptom.
//!
//! `step` is the mutating part of that order, kept free of any window or
//! renderer so it can be driven headlessly — by tests now, and by the
//! exported runtime later.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("ecs.zig");
const scene = @import("scene.zig");

const World = ecs.World;
const CommandBuffer = scene.CommandBuffer;
const Hierarchy = scene.Hierarchy;

/// The mutable state one frame advances.
pub const Stage = struct {
    world: *World,
    tree: *Hierarchy,
    commands: *CommandBuffer,
    gpa: Allocator,
};

pub const StepError = scene.command_buffer.FlushError;

/// Applies everything queued during the frame, then brings derived state back
/// into agreement with it.
///
/// A rejected command surfaces as an error *after* the whole step has run, so
/// one bad reparent cannot leave the world half-updated with stale transforms.
pub fn step(s: Stage) StepError!void {
    const flush_result = s.commands.flush(s.world, s.tree);

    // Runs even when the flush reported a problem: whatever did apply still
    // has to be reflected in the index and the transforms.
    try s.tree.refresh(s.world, s.gpa);
    scene.propagate2D(s.tree, s.world);
    scene.propagate3D(s.tree, s.world);

    return flush_result;
}

const testing = std.testing;
const Transform2D = scene.Transform2D;
const Node = scene.Node;

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    commands: CommandBuffer,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{
            .world = .init(gpa),
            .tree = .empty,
            .commands = .init(gpa),
            .gpa = gpa,
        };
    }

    fn deinit(self: *Fixture) void {
        self.commands.deinit();
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn stage(self: *Fixture) Stage {
        return .{
            .world = &self.world,
            .tree = &self.tree,
            .commands = &self.commands,
            .gpa = self.gpa,
        };
    }

    fn node(self: *Fixture, parent: ecs.Entity, x: f32) !ecs.Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        _ = try self.world.add(e, Transform2D{ .position = .init(x, 0) });
        return e;
    }
};

test "a queued reparent is visible to transforms in the same frame" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node(.none, 100);
    const b = try f.node(.none, 500);
    const child = try f.node(a, 1);

    try step(f.stage());
    try testing.expectEqual(@as(f32, 101), f.world.get(Transform2D, child).?.world.origin.x);

    // This is the ordering the whole frame contract exists for: queue during
    // the systems stage, and the flush, the depth index and propagation all
    // catch up before the frame ends.
    try f.commands.setParent(child, b);
    try step(f.stage());
    try testing.expectEqual(@as(f32, 501), f.world.get(Transform2D, child).?.world.origin.x);
}

test "a spawn queued mid-frame is fully live after the step" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, 10);
    try step(f.stage());

    const spawned = try f.commands.spawn(&f.world);
    try f.commands.add(spawned, Node{});
    try f.commands.add(spawned, Transform2D{ .position = .init(5, 0) });
    try f.commands.setParent(spawned, root);

    try step(f.stage());

    try testing.expect(f.world.isAlive(spawned));
    try testing.expectEqual(root, f.world.get(Node, spawned).?.parent);
    try testing.expectEqual(@as(u8, 1), f.world.get(Node, spawned).?.depth);
    try testing.expectEqual(@as(f32, 15), f.world.get(Transform2D, spawned).?.world.origin.x);
}

test "a queued destroy takes the subtree and leaves the rest consistent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, 0);
    const keep = try f.node(root, 1);
    const doomed = try f.node(root, 2);
    const grandchild = try f.node(doomed, 3);

    try f.commands.destroy(doomed);
    try step(f.stage());

    try testing.expect(!f.world.isAlive(doomed));
    try testing.expect(!f.world.isAlive(grandchild));
    try testing.expectEqual(@as(f32, 1), f.world.get(Transform2D, keep).?.world.origin.x);
    try Hierarchy.checkInvariants(&f.world);
}

test "a rejected command still leaves derived state up to date" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, 10);
    const child = try f.node(root, 1);
    const other = try f.node(.none, 700);

    // The first command is a cycle and must fail; the second must still apply,
    // and transforms must reflect it despite the error.
    try f.commands.setParent(root, child);
    try f.commands.setParent(other, root);

    try testing.expectError(error.Cycle, step(f.stage()));

    try testing.expectEqual(root, f.world.get(Node, other).?.parent);
    try testing.expectEqual(@as(f32, 710), f.world.get(Transform2D, other).?.world.origin.x);
    try Hierarchy.checkInvariants(&f.world);
}

test "stepping an empty world is a no-op" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    try step(f.stage());
    try step(f.stage());
    try testing.expectEqual(@as(u8, 0), f.tree.levelCount());
}
