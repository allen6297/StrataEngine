//! The shared parent/child structure and its depth index.
//!
//! One hierarchy serves both `Transform2D` and `Transform3D` — parent links,
//! depth, and cycle rules are about tree shape, not about matrices.
//!
//! Depth bucketing: every node stores its distance from a root, and the index
//! keeps a list of entities per level. Propagation runs level 0, then 1, then
//! 2, so a parent's world transform is always final before any child reads it.
//! Order within a level is irrelevant, which is what lets levels parallelize.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("../ecs.zig");
const Entity = ecs.Entity;
const World = ecs.World;

/// Deeper than any sane scene, and the bound that keeps the recursive subtree
/// walks below from needing an explicit stack.
pub const max_depth = 64;

/// Hierarchy links for one entity. Absent on entities that aren't in the tree.
///
/// `prev_sibling` makes unlinking O(1) instead of a walk from `first_child`,
/// and `last_child` makes appending O(1) — without it, loading a scene with N
/// siblings would be O(N^2).
pub const Node = struct {
    parent: Entity = .none,
    first_child: Entity = .none,
    last_child: Entity = .none,
    prev_sibling: Entity = .none,
    next_sibling: Entity = .none,
    /// Distance from a root. Maintained by `setParent`, read by `refresh`.
    depth: u8 = 0,
};

pub const SetParentError = error{
    /// Child or parent is dead, or lacks a `Node`.
    NotInTree,
    /// The proposed parent is the node itself or one of its descendants.
    Cycle,
    /// The move would push part of the subtree past `max_depth`.
    TooDeep,
    /// The requested insertion point is not a child of the target parent.
    NotASibling,
} || Allocator.Error;

pub const Hierarchy = struct {
    /// buckets[d] holds every entity at depth d. Rebuilt by `refresh`.
    buckets: [max_depth]std.ArrayList(Entity) = @splat(.empty),
    /// Highest level with any entity in it, so propagation can stop early.
    deepest: u8 = 0,
    /// Set by every structural change; cleared by `refresh`.
    dirty: bool = true,

    pub const empty: Hierarchy = .{};

    pub fn deinit(self: *Hierarchy, gpa: Allocator) void {
        for (&self.buckets) |*bucket| bucket.deinit(gpa);
        self.* = undefined;
    }

    /// Adds `e` to the tree as a root. Overwrites any existing links, so it is
    /// only correct on an entity that isn't already parented.
    pub fn addRoot(self: *Hierarchy, world: *World, e: Entity) Allocator.Error!void {
        std.debug.assert(!world.has(Node, e));
        _ = try world.add(e, Node{});
        self.dirty = true;
    }

    /// Reparents `child` under `new_parent`, or makes it a root when
    /// `new_parent` is `.none`. Appends to the end of the sibling list.
    pub fn setParent(
        self: *Hierarchy,
        world: *World,
        child: Entity,
        new_parent: Entity,
    ) SetParentError!void {
        return self.setParentBefore(world, child, new_parent, .none);
    }

    /// Reparents `child` under `new_parent`, inserting it directly before
    /// `before` — or appending when `before` is `.none`.
    ///
    /// Undo needs the ordered form: putting a node back under its old parent
    /// is not enough if it lands at the end of a list it used to sit in the
    /// middle of. Sibling order is authoring data, so restoring it exactly is
    /// part of restoring the tree.
    ///
    /// Validates fully before mutating, so a rejected move leaves the tree
    /// exactly as it was.
    pub fn setParentBefore(
        self: *Hierarchy,
        world: *World,
        child: Entity,
        new_parent: Entity,
        before: Entity,
    ) SetParentError!void {
        if (!world.has(Node, child)) return error.NotInTree;

        if (before != .none) {
            if (before == child) return error.NotASibling;
            const before_node = world.get(Node, before) orelse return error.NotInTree;
            if (before_node.parent != new_parent) return error.NotASibling;
        }

        var base_depth: u8 = 0;
        if (new_parent != .none) {
            if (new_parent == child) return error.Cycle;
            const parent_node = world.get(Node, new_parent) orelse return error.NotInTree;

            // Walking up from the proposed parent is bounded by max_depth.
            var walk = parent_node.parent;
            while (walk != .none) {
                if (walk == child) return error.Cycle;
                walk = (world.get(Node, walk) orelse break).parent;
            }

            base_depth = parent_node.depth + 1;
        }

        // Height is measured before anything moves, so `TooDeep` is detected
        // while the tree is still untouched.
        const height = subtreeHeight(world, child);
        if (@as(u32, base_depth) + height > max_depth - 1) return error.TooDeep;

        unlink(world, child);
        link(world, child, new_parent, before);
        setSubtreeDepth(world, child, base_depth);
        self.dirty = true;
    }

    /// Destroys `e` and everything below it, unlinking from its parent first.
    ///
    /// Entities carrying a `Node` must be destroyed through this rather than
    /// `World.destroy`, which would leave siblings pointing at a dead handle.
    pub fn destroy(self: *Hierarchy, world: *World, e: Entity) void {
        if (!world.has(Node, e)) {
            _ = world.destroy(e);
            return;
        }
        unlink(world, e);
        destroySubtree(world, e);
        self.dirty = true;
    }

    /// Rebuilds the depth index. Cheap to call every frame — it returns
    /// immediately unless something structural happened.
    ///
    /// This is a flat pass over the `Node` pool's dense arrays rather than a
    /// tree walk: `setParent` already maintains `depth`, so the index only has
    /// to be bucketed by a value that is already correct.
    pub fn refresh(self: *Hierarchy, world: *World, gpa: Allocator) Allocator.Error!void {
        if (!self.dirty) return;

        for (&self.buckets) |*bucket| bucket.clearRetainingCapacity();
        self.deepest = 0;

        if (world.pool(Node)) |pool| {
            for (pool.entities(), pool.values()) |e, node| {
                std.debug.assert(node.depth < max_depth);
                try self.buckets[node.depth].append(gpa, e);
                self.deepest = @max(self.deepest, node.depth);
            }
        }
        self.dirty = false;
    }

    /// Entities at depth `d`, in no particular order.
    pub fn level(self: *const Hierarchy, d: u8) []const Entity {
        if (d >= max_depth) return &.{};
        return self.buckets[d].items;
    }

    /// Number of levels currently populated.
    pub fn levelCount(self: *const Hierarchy) u8 {
        if (self.buckets[0].items.len == 0) return 0;
        return self.deepest + 1;
    }

    /// Asserts every link is consistent. Used by tests, and worth calling from
    /// the editor behind a debug flag once reparenting is user-driven.
    pub fn checkInvariants(world: *const World) !void {
        const pool = world.pool(Node) orelse return;

        for (pool.entities(), pool.values()) |e, node| {
            if (node.parent == .none) {
                if (node.depth != 0) return error.RootNotAtDepthZero;
                if (node.prev_sibling != .none or node.next_sibling != .none) {
                    return error.RootHasSiblings;
                }
            } else {
                const parent = world.get(Node, node.parent) orelse return error.DanglingParent;
                if (node.depth != parent.depth + 1) return error.DepthMismatch;

                // `e` must appear exactly once in its parent's child list.
                var seen: usize = 0;
                var walk = parent.first_child;
                var guard: usize = 0;
                while (walk != .none) : (guard += 1) {
                    if (guard > pool.len()) return error.ChildListCycle;
                    if (walk == e) seen += 1;
                    walk = (world.get(Node, walk) orelse return error.DanglingSibling).next_sibling;
                }
                if (seen != 1) return error.NotInParentChildList;
            }

            // Child list endpoints agree with the links.
            if (node.first_child == .none) {
                if (node.last_child != .none) return error.ChildEndpointMismatch;
            } else {
                if (node.last_child == .none) return error.ChildEndpointMismatch;
                const first = world.get(Node, node.first_child) orelse return error.DanglingChild;
                const last = world.get(Node, node.last_child) orelse return error.DanglingChild;
                if (first.prev_sibling != .none) return error.FirstChildHasPrev;
                if (last.next_sibling != .none) return error.LastChildHasNext;
                if (first.parent != e or last.parent != e) return error.ChildParentMismatch;
            }

            if (node.next_sibling != .none) {
                const next = world.get(Node, node.next_sibling) orelse return error.DanglingSibling;
                if (next.prev_sibling != e) return error.SiblingLinkMismatch;
                if (next.parent != node.parent) return error.SiblingParentMismatch;
            }
            if (node.prev_sibling != .none) {
                const prev = world.get(Node, node.prev_sibling) orelse return error.DanglingSibling;
                if (prev.next_sibling != e) return error.SiblingLinkMismatch;
            }
        }
    }
};

/// Detaches `e` from its parent's child list, leaving its own subtree intact.
fn unlink(world: *World, e: Entity) void {
    const node = world.get(Node, e).?;
    const parent = node.parent;
    const prev = node.prev_sibling;
    const next = node.next_sibling;

    node.parent = .none;
    node.prev_sibling = .none;
    node.next_sibling = .none;

    if (prev != .none) world.get(Node, prev).?.next_sibling = next;
    if (next != .none) world.get(Node, next).?.prev_sibling = prev;

    if (parent != .none) {
        const parent_node = world.get(Node, parent).?;
        if (parent_node.first_child == e) parent_node.first_child = next;
        if (parent_node.last_child == e) parent_node.last_child = prev;
    }
}

/// Links `child` into `parent`'s child list before `before`, or at the end
/// when `before` is `.none`. `child` must already be unlinked.
fn link(world: *World, child: Entity, parent: Entity, before: Entity) void {
    const child_node = world.get(Node, child).?;
    child_node.parent = parent;
    if (parent == .none) return;

    const parent_node = world.get(Node, parent).?;

    if (before != .none) {
        const before_node = world.get(Node, before).?;
        const prev = before_node.prev_sibling;

        child_node.prev_sibling = prev;
        child_node.next_sibling = before;
        before_node.prev_sibling = child;

        if (prev != .none) {
            world.get(Node, prev).?.next_sibling = child;
        } else {
            parent_node.first_child = child;
        }
        return;
    }

    if (parent_node.last_child == .none) {
        parent_node.first_child = child;
        parent_node.last_child = child;
    } else {
        const last = parent_node.last_child;
        world.get(Node, last).?.next_sibling = child;
        child_node.prev_sibling = last;
        parent_node.last_child = child;
    }
}

/// Recursion depth is bounded by `max_depth`; sibling breadth is a loop.
fn setSubtreeDepth(world: *World, e: Entity, depth: u8) void {
    const node = world.get(Node, e).?;
    node.depth = depth;

    var child = node.first_child;
    while (child != .none) {
        setSubtreeDepth(world, child, depth + 1);
        child = world.get(Node, child).?.next_sibling;
    }
}

/// Levels below `e`. A leaf has height 0.
fn subtreeHeight(world: *const World, e: Entity) u32 {
    var height: u32 = 0;
    var child = world.get(Node, e).?.first_child;
    while (child != .none) {
        height = @max(height, 1 + subtreeHeight(world, child));
        child = world.get(Node, child).?.next_sibling;
    }
    return height;
}

/// Destroys `e` and its descendants. `e` must already be unlinked.
fn destroySubtree(world: *World, e: Entity) void {
    var child = world.get(Node, e).?.first_child;
    while (child != .none) {
        const next = world.get(Node, child).?.next_sibling;
        destroySubtree(world, child);
        child = next;
    }
    _ = world.destroy(e);
}

const testing = std.testing;

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn node(self: *Fixture) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        return e;
    }

    fn nodeUnder(self: *Fixture, parent: Entity) !Entity {
        const e = try self.node();
        try self.tree.setParent(&self.world, e, parent);
        return e;
    }

    fn get(self: *Fixture, e: Entity) *Node {
        return self.world.get(Node, e).?;
    }

    fn children(self: *Fixture, e: Entity, buf: []Entity) []Entity {
        var n: usize = 0;
        var child = self.get(e).first_child;
        while (child != .none) : (n += 1) {
            buf[n] = child;
            child = self.get(child).next_sibling;
        }
        return buf[0..n];
    }

    fn check(self: *Fixture) !void {
        try Hierarchy.checkInvariants(&self.world);
    }
};

fn contains(haystack: []const Entity, needle: Entity) bool {
    return std.mem.indexOfScalar(Entity, haystack, needle) != null;
}

test "a new node is a root at depth 0" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const n = f.get(root);
    try testing.expectEqual(Entity.none, n.parent);
    try testing.expectEqual(Entity.none, n.first_child);
    try testing.expectEqual(@as(u8, 0), n.depth);
    try f.check();
}

test "setParent links the child and sets its depth" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.nodeUnder(root);
    const grandchild = try f.nodeUnder(child);

    try testing.expectEqual(root, f.get(child).parent);
    try testing.expectEqual(@as(u8, 1), f.get(child).depth);
    try testing.expectEqual(@as(u8, 2), f.get(grandchild).depth);
    try testing.expectEqual(child, f.get(root).first_child);
    try testing.expectEqual(child, f.get(root).last_child);
    try f.check();
}

test "children keep insertion order" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    var expected: [5]Entity = undefined;
    for (&expected) |*slot| slot.* = try f.nodeUnder(root);

    var buf: [8]Entity = undefined;
    try testing.expectEqualSlices(Entity, &expected, f.children(root, &buf));
    try f.check();
}

test "reparenting moves the whole subtree's depth" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node();
    const b = try f.node();
    const child = try f.nodeUnder(a);
    const grandchild = try f.nodeUnder(child);
    const deep = try f.nodeUnder(grandchild);

    const b_child = try f.nodeUnder(b);
    try testing.expectEqual(@as(u8, 1), f.get(b_child).depth);

    // Move `child` and its two descendants under b's child.
    try f.tree.setParent(&f.world, child, b_child);

    try testing.expectEqual(b_child, f.get(child).parent);
    try testing.expectEqual(@as(u8, 2), f.get(child).depth);
    try testing.expectEqual(@as(u8, 3), f.get(grandchild).depth);
    try testing.expectEqual(@as(u8, 4), f.get(deep).depth);
    try testing.expectEqual(Entity.none, f.get(a).first_child);
    try f.check();
}

test "reparenting to none makes a root" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.nodeUnder(root);
    const grandchild = try f.nodeUnder(child);

    try f.tree.setParent(&f.world, child, .none);

    try testing.expectEqual(Entity.none, f.get(child).parent);
    try testing.expectEqual(@as(u8, 0), f.get(child).depth);
    try testing.expectEqual(@as(u8, 1), f.get(grandchild).depth);
    try testing.expectEqual(Entity.none, f.get(root).first_child);
    try f.check();
}

test "a node cannot be parented to itself or to a descendant" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.nodeUnder(root);
    const grandchild = try f.nodeUnder(child);

    try testing.expectError(error.Cycle, f.tree.setParent(&f.world, root, root));
    try testing.expectError(error.Cycle, f.tree.setParent(&f.world, root, child));
    try testing.expectError(error.Cycle, f.tree.setParent(&f.world, root, grandchild));
    try f.check();
}

test "a rejected reparent leaves the tree untouched" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const child = try f.nodeUnder(root);
    const sibling = try f.nodeUnder(root);
    const grandchild = try f.nodeUnder(child);

    try testing.expectError(error.Cycle, f.tree.setParent(&f.world, root, grandchild));

    try testing.expectEqual(Entity.none, f.get(root).parent);
    try testing.expectEqual(root, f.get(child).parent);
    try testing.expectEqual(root, f.get(sibling).parent);
    try testing.expectEqual(child, f.get(grandchild).parent);
    var buf: [8]Entity = undefined;
    try testing.expectEqualSlices(Entity, &.{ child, sibling }, f.children(root, &buf));
    try f.check();
}

test "a dead or treeless entity is not reparentable" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const loose = try f.world.create(); // alive, but has no Node
    const dead = try f.node();
    f.tree.destroy(&f.world, dead);

    try testing.expectError(error.NotInTree, f.tree.setParent(&f.world, loose, root));
    try testing.expectError(error.NotInTree, f.tree.setParent(&f.world, root, loose));
    try testing.expectError(error.NotInTree, f.tree.setParent(&f.world, dead, root));
    try testing.expectError(error.NotInTree, f.tree.setParent(&f.world, root, dead));
    try f.check();
}

test "exceeding max depth is rejected without mutating" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // A chain occupying every legal depth, 0 .. max_depth-1.
    var chain: [max_depth]Entity = undefined;
    chain[0] = try f.node();
    for (1..max_depth) |i| chain[i] = try f.nodeUnder(chain[i - 1]);
    try testing.expectEqual(@as(u8, max_depth - 1), f.get(chain[max_depth - 1]).depth);

    // One more level anywhere on that chain is one too many.
    const extra = try f.node();
    try testing.expectError(error.TooDeep, f.tree.setParent(&f.world, extra, chain[max_depth - 1]));
    try testing.expectEqual(Entity.none, f.get(extra).parent);

    // Moving a two-node subtree under the second-to-last link also overflows.
    const stem = try f.node();
    _ = try f.nodeUnder(stem);
    try testing.expectError(error.TooDeep, f.tree.setParent(&f.world, stem, chain[max_depth - 2]));
    try testing.expectEqual(Entity.none, f.get(stem).parent);
    try f.check();
}

test "unlinking from the middle of a sibling list keeps it intact" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const other = try f.node();
    var kids: [5]Entity = undefined;
    for (&kids) |*slot| slot.* = try f.nodeUnder(root);

    var buf: [8]Entity = undefined;

    try f.tree.setParent(&f.world, kids[2], other); // middle
    try testing.expectEqualSlices(Entity, &.{ kids[0], kids[1], kids[3], kids[4] }, f.children(root, &buf));
    try f.check();

    try f.tree.setParent(&f.world, kids[0], other); // first
    try testing.expectEqualSlices(Entity, &.{ kids[1], kids[3], kids[4] }, f.children(root, &buf));
    try f.check();

    try f.tree.setParent(&f.world, kids[4], other); // last
    try testing.expectEqualSlices(Entity, &.{ kids[1], kids[3] }, f.children(root, &buf));
    try f.check();

    try testing.expectEqualSlices(Entity, &.{ kids[2], kids[0], kids[4] }, f.children(other, &buf));
}

test "destroy removes the entire subtree" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const keep = try f.nodeUnder(root);
    const doomed = try f.nodeUnder(root);
    const child = try f.nodeUnder(doomed);
    const grandchild = try f.nodeUnder(child);

    f.tree.destroy(&f.world, doomed);

    try testing.expect(!f.world.isAlive(doomed));
    try testing.expect(!f.world.isAlive(child));
    try testing.expect(!f.world.isAlive(grandchild));
    try testing.expect(f.world.isAlive(root));
    try testing.expect(f.world.isAlive(keep));

    var buf: [8]Entity = undefined;
    try testing.expectEqualSlices(Entity, &.{keep}, f.children(root, &buf));
    try f.check();
}

test "destroying a root leaves other roots alone" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const a = try f.node();
    const b = try f.node();
    _ = try f.nodeUnder(a);

    f.tree.destroy(&f.world, a);
    try testing.expect(!f.world.isAlive(a));
    try testing.expect(f.world.isAlive(b));
    try testing.expectEqual(@as(usize, 1), f.world.count(Node));
    try f.check();
}

test "depth buckets group entities by level" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node();
    const a = try f.nodeUnder(root);
    const b = try f.nodeUnder(root);
    const c = try f.nodeUnder(a);

    try f.tree.refresh(&f.world, f.gpa);

    try testing.expectEqual(@as(u8, 3), f.tree.levelCount());
    try testing.expectEqualSlices(Entity, &.{root}, f.tree.level(0));
    try testing.expectEqual(@as(usize, 2), f.tree.level(1).len);
    try testing.expect(contains(f.tree.level(1), a));
    try testing.expect(contains(f.tree.level(1), b));
    try testing.expectEqualSlices(Entity, &.{c}, f.tree.level(2));

    // Reparenting re-buckets on the next refresh.
    try f.tree.setParent(&f.world, c, root);
    try f.tree.refresh(&f.world, f.gpa);
    try testing.expectEqual(@as(u8, 2), f.tree.levelCount());
    try testing.expectEqual(@as(usize, 3), f.tree.level(1).len);
    try testing.expectEqual(@as(usize, 0), f.tree.level(2).len);
}

test "an empty tree has no levels" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    try f.tree.refresh(&f.world, f.gpa);
    try testing.expectEqual(@as(u8, 0), f.tree.levelCount());
    try testing.expectEqual(@as(usize, 0), f.tree.level(0).len);
}

test "randomised reparenting preserves every invariant" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var nodes: [60]Entity = undefined;
    for (&nodes) |*slot| slot.* = try f.node();

    var prng: std.Random.DefaultPrng = .init(0xC0FFEE);
    const rand = prng.random();

    var applied: usize = 0;
    for (0..3000) |_| {
        const child = nodes[rand.uintLessThan(usize, nodes.len)];
        const parent = if (rand.uintLessThan(u8, 8) == 0)
            Entity.none
        else
            nodes[rand.uintLessThan(usize, nodes.len)];

        f.tree.setParent(&f.world, child, parent) catch |err| switch (err) {
            error.Cycle, error.TooDeep => continue,
            else => return err,
        };
        applied += 1;
        try f.check();
    }

    // The random walk should actually be exercising the happy path.
    try testing.expect(applied > 1000);

    try f.tree.refresh(&f.world, f.gpa);
    var counted: usize = 0;
    for (0..f.tree.levelCount()) |d| {
        for (f.tree.level(@intCast(d))) |e| {
            try testing.expectEqual(@as(u8, @intCast(d)), f.get(e).depth);
            counted += 1;
        }
    }
    try testing.expectEqual(nodes.len, counted);
}

test "randomised destruction preserves every invariant" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var prng: std.Random.DefaultPrng = .init(0xBADF00D);
    const rand = prng.random();

    var nodes: std.ArrayList(Entity) = .empty;
    defer nodes.deinit(testing.allocator);

    for (0..1200) |_| {
        if (nodes.items.len > 12 and rand.uintLessThan(u8, 3) == 0) {
            const i = rand.uintLessThan(usize, nodes.items.len);
            f.tree.destroy(&f.world, nodes.items[i]);
            // Drop every handle the subtree destruction invalidated.
            var w: usize = 0;
            for (nodes.items) |e| {
                if (f.world.isAlive(e)) {
                    nodes.items[w] = e;
                    w += 1;
                }
            }
            nodes.shrinkRetainingCapacity(w);
        } else {
            const e = try f.node();
            if (nodes.items.len > 0 and rand.boolean()) {
                const parent = nodes.items[rand.uintLessThan(usize, nodes.items.len)];
                f.tree.setParent(&f.world, e, parent) catch |err| switch (err) {
                    error.Cycle, error.TooDeep => {},
                    else => return err,
                };
            }
            try nodes.append(testing.allocator, e);
        }
        try f.check();
    }

    try testing.expectEqual(nodes.items.len, f.world.count(Node));
}
