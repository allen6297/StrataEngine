//! Sparse-set component storage.
//!
//! Per component type: a sparse array indexed by entity slot holding a position
//! into a dense array, and dense arrays of handles and values kept in lockstep.
//! Iterating one component type walks the dense arrays and is contiguous.
//! Joining types iterates the smallest dense array and probes the others.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Entity = @import("entity.zig").Entity;

/// Marks a slot with no component of this type.
const empty_slot: u32 = std.math.maxInt(u32);

/// Entity-to-position mapping, without the component values.
///
/// Kept separate from `Pool` because everything that drives iteration needs the
/// handles and positions but not the values — and because the dense handle
/// array has the same type for every component, which is what lets a join pick
/// its smallest set without knowing that set's component type.
pub const SparseSet = struct {
    /// Entity slot -> dense position, or `empty_slot`.
    sparse: std.ArrayList(u32) = .empty,
    /// Dense position -> the handle occupying it.
    dense: std.ArrayList(Entity) = .empty,

    pub const empty: SparseSet = .{};

    pub fn deinit(self: *SparseSet, gpa: Allocator) void {
        self.sparse.deinit(gpa);
        self.dense.deinit(gpa);
        self.* = undefined;
    }

    /// Dense position of `e`, or null if absent.
    ///
    /// The handle comparison is what rejects a stale handle whose slot has
    /// since been recycled into this set by a different entity.
    pub fn find(self: SparseSet, e: Entity) ?u32 {
        const slot = e.index();
        if (slot >= self.sparse.items.len) return null;
        const pos = self.sparse.items[slot];
        if (pos == empty_slot) return null;
        if (self.dense.items[pos] != e) return null;
        return pos;
    }

    pub fn contains(self: SparseSet, e: Entity) bool {
        return self.find(e) != null;
    }

    pub fn len(self: SparseSet) usize {
        return self.dense.items.len;
    }

    pub fn entities(self: SparseSet) []const Entity {
        return self.dense.items;
    }

    /// Appends `e` and returns its dense position. `e` must not already be here.
    fn insert(self: *SparseSet, gpa: Allocator, e: Entity) Allocator.Error!u32 {
        std.debug.assert(!self.contains(e));

        const slot = e.index();
        if (slot >= self.sparse.items.len) {
            const old_len = self.sparse.items.len;
            try self.sparse.resize(gpa, slot + 1);
            @memset(self.sparse.items[old_len..], empty_slot);
        }

        const pos: u32 = @intCast(self.dense.items.len);
        try self.dense.append(gpa, e);
        self.sparse.items[slot] = pos;
        return pos;
    }

    /// Removes `e` and returns the dense position it vacated, which the back
    /// element has been swapped into. Null if `e` was absent.
    ///
    /// Callers holding parallel dense arrays must mirror the same swap-pop.
    fn remove(self: *SparseSet, e: Entity) ?u32 {
        const pos = self.find(e) orelse return null;

        const back = self.dense.items[self.dense.items.len - 1];
        self.dense.items[pos] = back;
        self.sparse.items[back.index()] = pos;
        _ = self.dense.pop();
        // Last, so that removing the back element still clears its own slot
        // rather than the line above re-pointing it.
        self.sparse.items[e.index()] = empty_slot;
        return pos;
    }
};

/// Storage for one component type.
pub fn Pool(comptime T: type) type {
    return struct {
        set: SparseSet = .empty,
        /// Dense position -> value. Parallel to `set.dense`.
        items: std.ArrayList(T) = .empty,

        const Self = @This();

        pub const empty: Self = .{};

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.set.deinit(gpa);
            self.items.deinit(gpa);
            self.* = undefined;
        }

        pub fn len(self: Self) usize {
            return self.items.items.len;
        }

        pub fn contains(self: Self, e: Entity) bool {
            return self.set.contains(e);
        }

        pub fn get(self: Self, e: Entity) ?*T {
            const pos = self.set.find(e) orelse return null;
            return &self.items.items[pos];
        }

        /// Adds `value` to `e`, or overwrites what's already there.
        pub fn put(self: *Self, gpa: Allocator, e: Entity, value: T) Allocator.Error!*T {
            if (self.set.find(e)) |pos| {
                self.items.items[pos] = value;
                return &self.items.items[pos];
            }
            const pos = try self.set.insert(gpa, e);
            errdefer _ = self.set.remove(e);
            try self.items.append(gpa, value);
            return &self.items.items[pos];
        }

        /// Returns false if `e` had no component of this type.
        pub fn remove(self: *Self, e: Entity) bool {
            const pos = self.set.remove(e) orelse return false;
            self.items.items[pos] = self.items.items[self.items.items.len - 1];
            _ = self.items.pop();
            return true;
        }

        /// Handles in dense order, parallel to `values`.
        pub fn entities(self: Self) []const Entity {
            return self.set.entities();
        }

        /// Values in dense order, parallel to `entities`. Contiguous.
        pub fn values(self: Self) []T {
            return self.items.items;
        }
    };
}

const testing = std.testing;

test "insert, find, remove" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    const a: Entity = .init(0, 0);
    const b: Entity = .init(1, 0);

    try testing.expect(pool.get(a) == null);
    _ = try pool.put(gpa, a, 10);
    _ = try pool.put(gpa, b, 20);

    try testing.expectEqual(@as(u32, 10), pool.get(a).?.*);
    try testing.expectEqual(@as(u32, 20), pool.get(b).?.*);
    try testing.expectEqual(@as(usize, 2), pool.len());

    try testing.expect(pool.remove(a));
    try testing.expect(!pool.remove(a));
    try testing.expect(pool.get(a) == null);
    try testing.expectEqual(@as(u32, 20), pool.get(b).?.*);
    try testing.expectEqual(@as(usize, 1), pool.len());
}

test "put on an existing entity overwrites in place" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    const a: Entity = .init(0, 0);
    _ = try pool.put(gpa, a, 10);
    _ = try pool.put(gpa, a, 11);

    try testing.expectEqual(@as(usize, 1), pool.len());
    try testing.expectEqual(@as(u32, 11), pool.get(a).?.*);
}

test "a recycled slot does not inherit the old entity's component" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    const old: Entity = .init(4, 0);
    const recycled: Entity = .init(4, 1);

    _ = try pool.put(gpa, old, 99);
    try testing.expect(pool.get(recycled) == null);
    try testing.expect(!pool.remove(recycled));
    try testing.expectEqual(@as(u32, 99), pool.get(old).?.*);
}

test "removal keeps the dense arrays packed and in lockstep" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    for (0..8) |i| {
        _ = try pool.put(gpa, .init(@intCast(i), 0), @intCast(i * 10));
    }
    // Remove from the front, the middle, and the back.
    try testing.expect(pool.remove(.init(0, 0)));
    try testing.expect(pool.remove(.init(4, 0)));
    try testing.expect(pool.remove(.init(7, 0)));

    try testing.expectEqual(@as(usize, 5), pool.len());
    try testing.expectEqual(@as(usize, 5), pool.entities().len);
    try testing.expectEqual(@as(usize, 5), pool.values().len);

    // Every surviving entity still maps to its own value, wherever it landed.
    for (pool.entities(), pool.values()) |e, v| {
        try testing.expectEqual(e.index() * 10, v);
        try testing.expectEqual(v, pool.get(e).?.*);
    }
    for ([_]u32{ 0, 4, 7 }) |slot| {
        try testing.expect(pool.get(.init(slot, 0)) == null);
    }
}

test "removing every element empties the pool" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    for (0..4) |i| _ = try pool.put(gpa, .init(@intCast(i), 0), 0);
    for (0..4) |i| try testing.expect(pool.remove(.init(@intCast(i), 0)));

    try testing.expectEqual(@as(usize, 0), pool.len());
    for (0..4) |i| _ = try pool.put(gpa, .init(@intCast(i), 0), 7);
    try testing.expectEqual(@as(usize, 4), pool.len());
}

test "zero-sized components" {
    const gpa = testing.allocator;
    const Tag = struct {};
    var pool: Pool(Tag) = .empty;
    defer pool.deinit(gpa);

    const a: Entity = .init(3, 0);
    _ = try pool.put(gpa, a, .{});
    try testing.expect(pool.contains(a));
    try testing.expectEqual(@as(usize, 1), pool.len());
    try testing.expect(pool.remove(a));
    try testing.expect(!pool.contains(a));
}

test "sparse growth is driven by slot index, not insertion count" {
    const gpa = testing.allocator;
    var pool: Pool(u32) = .empty;
    defer pool.deinit(gpa);

    _ = try pool.put(gpa, .init(1000, 0), 1);
    try testing.expectEqual(@as(usize, 1), pool.len());
    try testing.expectEqual(@as(usize, 1001), pool.set.sparse.items.len);
    try testing.expect(pool.get(.init(500, 0)) == null);
}
