//! Deferred structural changes, applied at frame boundaries.
//!
//! Systems iterate dense arrays; component removal swap-pops them. Queueing the
//! change and applying it after iteration ends is what keeps a system from
//! reshaping the array it is walking.
//!
//! `spawn` is the exception — it applies immediately. Allocating an entity slot
//! touches only the slot array, never a pool's dense array, so it cannot
//! disturb an iteration in progress. That lets it hand back a usable handle
//! right away, which every queued `add` for that entity then refers to.
//!
//! This lives beside the scene tree rather than in `ecs/` because two of its
//! four commands are tree operations: `destroy` means subtree destruction, and
//! `setParent` is a reparent. Putting it here keeps the dependency pointing one
//! way — scene knows about the ECS, the ECS knows nothing about scene.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("../ecs.zig");
const hierarchy = @import("hierarchy.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Hierarchy = hierarchy.Hierarchy;

pub const FlushError = hierarchy.SetParentError;

const Command = union(enum) {
    destroy: Entity,
    set_parent: struct { child: Entity, parent: Entity },
    add: struct {
        entity: Entity,
        value: *const anyopaque,
        apply: *const fn (*World, Entity, *const anyopaque) Allocator.Error!void,
    },
    remove: struct {
        entity: Entity,
        apply: *const fn (*World, Entity) void,
    },
};

pub const CommandBuffer = struct {
    gpa: Allocator,
    commands: std.ArrayList(Command) = .empty,
    /// Backing store for queued component values. An arena rather than a byte
    /// list because each value needs its own type's alignment, which a
    /// `[]u8` base pointer cannot promise.
    values: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) CommandBuffer {
        return .{ .gpa = gpa, .values = .init(gpa) };
    }

    pub fn deinit(self: *CommandBuffer) void {
        self.commands.deinit(self.gpa);
        self.values.deinit();
        self.* = undefined;
    }

    /// Allocates an entity immediately and returns its handle. Safe mid-frame:
    /// see the note at the top of this file.
    pub fn spawn(self: *CommandBuffer, world: *World) Allocator.Error!Entity {
        _ = self;
        return world.create();
    }

    /// Queues destruction of `e` and everything below it in the tree.
    pub fn destroy(self: *CommandBuffer, e: Entity) Allocator.Error!void {
        try self.commands.append(self.gpa, .{ .destroy = e });
    }

    /// Queues a reparent. `.none` makes `e` a root.
    pub fn setParent(self: *CommandBuffer, child: Entity, parent: Entity) Allocator.Error!void {
        try self.commands.append(self.gpa, .{ .set_parent = .{ .child = child, .parent = parent } });
    }

    /// Queues adding `value` to `e`. The value is copied now, so the caller's
    /// copy need not outlive this call.
    pub fn add(self: *CommandBuffer, e: Entity, value: anytype) Allocator.Error!void {
        const T = @TypeOf(value);
        const stored = try self.values.allocator().create(T);
        stored.* = value;

        const impl = struct {
            fn apply(w: *World, target: Entity, ptr: *const anyopaque) Allocator.Error!void {
                // The entity may have been destroyed by an earlier command in
                // the same flush; dropping the add is the sane outcome.
                if (!w.isAlive(target)) return;
                const typed: *const T = @ptrCast(@alignCast(ptr));
                _ = try w.add(target, typed.*);
            }
        };

        try self.commands.append(self.gpa, .{ .add = .{
            .entity = e,
            .value = stored,
            .apply = impl.apply,
        } });
    }

    /// Queues removal of `e`'s `T` component.
    pub fn remove(self: *CommandBuffer, comptime T: type, e: Entity) Allocator.Error!void {
        const impl = struct {
            fn apply(w: *World, target: Entity) void {
                _ = w.remove(T, target);
            }
        };

        try self.commands.append(self.gpa, .{ .remove = .{
            .entity = e,
            .apply = impl.apply,
        } });
    }

    pub fn isEmpty(self: *const CommandBuffer) bool {
        return self.commands.items.len == 0;
    }

    /// Applies every queued command in order, then clears the buffer.
    ///
    /// A command naming an entity that a previous command destroyed is skipped
    /// rather than treated as an error — that ordering is normal. Rejected
    /// reparents are not: the flush still drains completely, and the first such
    /// error is returned once it has.
    pub fn flush(self: *CommandBuffer, world: *World, tree: *Hierarchy) FlushError!void {
        var first_error: ?FlushError = null;

        for (self.commands.items) |command| switch (command) {
            .destroy => |e| tree.destroy(world, e),

            .set_parent => |sp| {
                if (!world.isAlive(sp.child)) continue;
                if (sp.parent != .none and !world.isAlive(sp.parent)) continue;
                tree.setParent(world, sp.child, sp.parent) catch |err| {
                    if (first_error == null) first_error = err;
                };
            },

            .add => |a| a.apply(world, a.entity, a.value) catch |err| {
                if (first_error == null) first_error = err;
            },

            .remove => |r| {
                if (!world.isAlive(r.entity)) continue;
                r.apply(world, r.entity);
            },
        };

        self.commands.clearRetainingCapacity();
        _ = self.values.reset(.retain_capacity);

        if (first_error) |err| return err;
    }
};

const testing = std.testing;

const Node = hierarchy.Node;
const Health = struct { hp: u32 };
const Doomed = struct {};

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    cmd: CommandBuffer,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .cmd = .init(gpa), .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.cmd.deinit();
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn node(self: *Fixture) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        return e;
    }

    fn flush(self: *Fixture) !void {
        try self.cmd.flush(&self.world, &self.tree);
    }
};

test "spawn hands back a live handle before the flush" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.cmd.spawn(&f.world);
    try testing.expect(f.world.isAlive(e));

    try f.cmd.add(e, Health{ .hp = 5 });
    try testing.expect(!f.world.has(Health, e)); // still queued
    try f.flush();
    try testing.expectEqual(@as(u32, 5), f.world.get(Health, e).?.hp);
}

test "queued add and remove apply in order at flush" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.world.create();
    _ = try f.world.add(e, Health{ .hp = 1 });

    try f.cmd.add(e, Health{ .hp = 2 });
    try f.cmd.remove(Health, e);
    try f.cmd.add(e, Health{ .hp = 3 });

    try testing.expectEqual(@as(u32, 1), f.world.get(Health, e).?.hp);
    try f.flush();
    try testing.expectEqual(@as(u32, 3), f.world.get(Health, e).?.hp);
    try testing.expect(f.cmd.isEmpty());
}

test "values of several types survive to the flush" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.world.create();
    try f.cmd.add(e, Health{ .hp = 77 });
    try f.cmd.add(e, @as(u8, 3));
    try f.cmd.add(e, @as(f64, 2.5));
    try f.cmd.add(e, Doomed{});
    try f.cmd.add(e, @as(u64, 0xDEADBEEF));
    try f.flush();

    try testing.expectEqual(@as(u32, 77), f.world.get(Health, e).?.hp);
    try testing.expectEqual(@as(u8, 3), f.world.get(u8, e).?.*);
    try testing.expectEqual(@as(f64, 2.5), f.world.get(f64, e).?.*);
    try testing.expectEqual(@as(u64, 0xDEADBEEF), f.world.get(u64, e).?.*);
    try testing.expect(f.world.has(Doomed, e));
}

test "queued destroy takes the whole subtree" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.node();
    const grandchild = try f.node();
    try f.tree.setParent(&f.world, child, root);
    try f.tree.setParent(&f.world, grandchild, child);

    try f.cmd.destroy(child);
    try testing.expect(f.world.isAlive(child));

    try f.flush();
    try testing.expect(f.world.isAlive(root));
    try testing.expect(!f.world.isAlive(child));
    try testing.expect(!f.world.isAlive(grandchild));
    try Hierarchy.checkInvariants(&f.world);
}

test "commands naming an entity destroyed earlier in the flush are skipped" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const doomed = try f.node();
    try f.tree.setParent(&f.world, doomed, root);

    try f.cmd.destroy(doomed);
    try f.cmd.add(doomed, Health{ .hp = 1 });
    try f.cmd.remove(Health, doomed);
    try f.cmd.setParent(doomed, root);

    try f.flush(); // must not error, assert, or resurrect anything
    try testing.expect(!f.world.isAlive(doomed));
    try testing.expectEqual(@as(usize, 0), f.world.count(Health));
    try Hierarchy.checkInvariants(&f.world);
}

test "queued reparent applies at flush" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node();
    const b = try f.node();
    const child = try f.node();
    try f.tree.setParent(&f.world, child, a);

    try f.cmd.setParent(child, b);
    try testing.expectEqual(a, f.world.get(Node, child).?.parent);

    try f.flush();
    try testing.expectEqual(b, f.world.get(Node, child).?.parent);
    try Hierarchy.checkInvariants(&f.world);
}

test "flush drains fully and reports the first rejected reparent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.node();
    const other = try f.node();
    try f.tree.setParent(&f.world, child, root);

    try f.cmd.setParent(root, child); // cycle
    try f.cmd.setParent(other, root); // must still be applied
    try f.cmd.add(other, Health{ .hp = 9 });

    try testing.expectError(error.Cycle, f.flush());

    try testing.expectEqual(root, f.world.get(Node, other).?.parent);
    try testing.expectEqual(@as(u32, 9), f.world.get(Health, other).?.hp);
    try testing.expect(f.cmd.isEmpty());
    try Hierarchy.checkInvariants(&f.world);
}

test "the buffer survives reuse across many flushes" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var live: [32]Entity = undefined;
    for (&live) |*slot| slot.* = try f.cmd.spawn(&f.world);

    for (0..25) |round| {
        for (live) |e| try f.cmd.add(e, Health{ .hp = @intCast(round) });
        try f.flush();
        for (live) |e| try testing.expectEqual(@as(u32, @intCast(round)), f.world.get(Health, e).?.hp);
    }
}

test "a system can queue changes while iterating the pool it is changing" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Half the entities get marked for deletion, interleaved so that immediate
    // removal would swap-pop entries the iteration has not reached yet.
    for (0..64) |i| {
        const e = try f.cmd.spawn(&f.world);
        _ = try f.world.add(e, Health{ .hp = @intCast(i) });
        if (i % 2 == 0) _ = try f.world.add(e, Doomed{});
    }

    var visited: usize = 0;
    var it = f.world.view(.{ Health, Doomed }).iterator();
    while (it.next()) |item| {
        visited += 1;
        try f.cmd.remove(Health, item.entity);
        try f.cmd.remove(Doomed, item.entity);
        const spawned = try f.cmd.spawn(&f.world);
        try f.cmd.add(spawned, Health{ .hp = 1000 });
    }

    try testing.expectEqual(@as(usize, 32), visited);
    // Nothing has changed yet: the system only queued.
    try testing.expectEqual(@as(usize, 64), f.world.count(Health));

    try f.flush();
    try testing.expectEqual(@as(usize, 0), f.world.count(Doomed));
    try testing.expectEqual(@as(usize, 64), f.world.count(Health)); // 32 kept + 32 new

    var odd: usize = 0;
    var fresh: usize = 0;
    for (f.world.pool(Health).?.values()) |h| {
        if (h.hp == 1000) fresh += 1 else if (h.hp % 2 == 1) odd += 1;
    }
    try testing.expectEqual(@as(usize, 32), odd);
    try testing.expectEqual(@as(usize, 32), fresh);
}
