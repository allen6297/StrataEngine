//! The frame.
//!
//! Every stage that mutates the world slots into one order, and the order is
//! the contract the rest of the engine is written against:
//!
//!     input -> systems/scripts -> command flush -> hierarchy refresh
//!           -> transform propagate -> physics -> transform propagate
//!           -> render
//!
//! The flush has to land after all systems and before propagation. A reparent
//! queued by a script during the systems stage must be visible to the depth
//! index in the same frame; flush it later and every such change lags by a
//! frame, which is close to impossible to diagnose from the symptom.
//!
//! Physics sits between two propagations because it reads world transforms
//! and writes local ones. The first brings the world matrices up to date with
//! whatever scripts and the command flush just changed; the second folds the
//! solver's answer back in. The second only runs when there is a server, so a
//! world without physics still propagates exactly once.
//!
//! Physics also runs on a fixed timestep rather than the frame interval. A
//! solver fed a variable dt gives different answers on different machines and
//! behaves worst exactly when the frame rate is worst — a dropped frame
//! becomes a body tunnelling through a floor. `Clock` turns however long the
//! frame took into a whole number of fixed ticks.
//!
//! `step` is the mutating part of that order, kept free of any window or
//! renderer so it can be driven headlessly — by tests now, and by the
//! exported runtime later.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("ecs.zig");
const scene = @import("scene.zig");
const physics = @import("physics.zig");

const World = ecs.World;
const CommandBuffer = scene.CommandBuffer;
const Hierarchy = scene.Hierarchy;

/// Turns real elapsed time into a whole number of fixed-size ticks.
///
/// The leftover is carried, so ticks stay in step with wall clock over time
/// without any single one being shorter or longer than the rest.
pub const Clock = struct {
    /// Seconds per tick. 60Hz, which is what nearly everything else assumes.
    fixed_dt: f32 = 1.0 / 60.0,
    /// Most ticks one frame may run. Without a ceiling, a frame that hangs —
    /// a breakpoint, a window drag, a slow scene load — comes back owing
    /// hundreds of ticks, and running them all makes the next frame hang too.
    /// Falling behind in slow motion beats a spiral that never recovers.
    max_ticks: u32 = 8,
    accumulated: f32 = 0,

    /// How many ticks `dt` has earned. Call once per frame.
    pub fn ticks(self: *Clock, dt: f32) u32 {
        // A negative or absurd dt means the frame clock misbehaved, not that
        // time really jumped; treat it as one frame's worth.
        const safe = if (dt > 0 and dt < 1) dt else self.fixed_dt;
        self.accumulated += safe;

        var count: u32 = 0;
        while (self.accumulated >= self.fixed_dt and count < self.max_ticks) : (count += 1) {
            self.accumulated -= self.fixed_dt;
        }

        // Dropped ticks are dropped, not banked. Keeping them would guarantee
        // the ceiling is hit again next frame.
        if (count == self.max_ticks) self.accumulated = 0;
        return count;
    }
};

/// The mutable state one frame advances.
pub const Stage = struct {
    world: *World,
    tree: *Hierarchy,
    commands: *CommandBuffer,
    gpa: Allocator,
    /// Absent in the editor, which deliberately does not simulate, and in any
    /// world that has no bodies.
    physics: ?*physics.Server2D = null,
    /// Seconds since the previous frame. Only read when `physics` is set.
    dt: f32 = 0,
    /// Owned by the caller so it survives across frames.
    clock: ?*Clock = null,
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

    if (s.physics) |server| {
        // Bodies for anything created since the last frame, including by the
        // flush just above.
        server.sync(s.world);

        // Contacts accumulate across this frame's ticks and are read after the
        // step returns, so the reset belongs here rather than in the solver.
        server.beginFrame();

        var clock: Clock = .{};
        const ticker = s.clock orelse &clock;
        const count = ticker.ticks(s.dt);
        for (0..count) |_| server.step(s.world, ticker.fixed_dt);

        // Only when the solver actually moved something.
        if (count > 0) scene.propagate2D(s.tree, s.world);
    }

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

test "a clock turns elapsed time into whole ticks" {
    var clock: Clock = .{ .fixed_dt = 0.1 };

    try testing.expectEqual(@as(u32, 0), clock.ticks(0.05));
    // The leftover carries, so two half-ticks make one.
    try testing.expectEqual(@as(u32, 1), clock.ticks(0.05));
    try testing.expectEqual(@as(u32, 2), clock.ticks(0.2));
}

test "a clock does not drift over many frames" {
    var clock: Clock = .{ .fixed_dt = 1.0 / 60.0 };

    // A frame interval that is not a multiple of the tick: naive truncation
    // would lose time on every frame and the simulation would run slow.
    var total: u32 = 0;
    for (0..1000) |_| total += clock.ticks(1.0 / 144.0);

    const expected = 1000.0 / 144.0 * 60.0;
    try testing.expect(@abs(@as(f32, @floatFromInt(total)) - expected) < 2);
}

test "a stalled frame is capped rather than making the next one stall" {
    var clock: Clock = .{ .fixed_dt = 1.0 / 60.0, .max_ticks = 4 };

    // Half a second owed at 60Hz is thirty ticks; running them all would take
    // longer than the frame that has to display the result.
    try testing.expectEqual(@as(u32, 4), clock.ticks(0.5));
    // And the debt is not carried, or the next frame is capped too.
    try testing.expectEqual(@as(u32, 0), clock.ticks(0.001));
}

test "a nonsense dt does not stall or explode the simulation" {
    var clock: Clock = .{ .fixed_dt = 1.0 / 60.0 };

    // Both are things a frame clock produces in practice: a negative interval
    // across a clock adjustment, and a huge one across a breakpoint.
    try testing.expectEqual(@as(u32, 1), clock.ticks(-5));
    try testing.expectEqual(@as(u32, 1), clock.ticks(10_000));
}

test "step runs physics on fixed ticks and leaves transforms consistent" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa);
    defer fixture.deinit();

    var server: physics.Server2D = .init(.{});
    defer server.deinit();
    var clock: Clock = .{};

    const e = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, e);
    _ = try fixture.world.add(e, Transform2D{ .position = .{ .x = 0, .y = 0 } });
    _ = try fixture.world.add(e, physics.RigidBody2D{});
    _ = try fixture.world.add(e, physics.CollisionShape2D{ .size = .{ .x = 32, .y = 32 } });

    var stage = fixture.stage();
    stage.physics = &server;
    stage.clock = &clock;
    stage.dt = 1.0 / 60.0;

    for (0..60) |_| try step(stage);

    const t = fixture.world.get(Transform2D, e).?;
    try testing.expect(t.position.y > 400 and t.position.y < 600);
    // The world matrix has to agree with the position physics just wrote, or
    // rendering draws the body a frame behind where it is.
    try testing.expectEqual(t.position.y, t.world.origin.y);
}

test "a world without physics propagates exactly as before" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa);
    defer fixture.deinit();

    const e = try fixture.node(.none, 42);
    try step(fixture.stage());

    try testing.expectEqual(@as(f32, 42), fixture.world.get(Transform2D, e).?.world.origin.x);
}
