//! The entity world: slot allocation plus one `Pool` per component type.

const std = @import("std");
const Allocator = std.mem.Allocator;

const entity_mod = @import("entity.zig");
const pool_mod = @import("pool.zig");

pub const Entity = entity_mod.Entity;
pub const Entities = entity_mod.Entities;
pub const Pool = pool_mod.Pool;

/// Identifies a component type at runtime by the address of a per-type global.
const TypeId = *const anyopaque;

fn typeId(comptime T: type) TypeId {
    const Holder = struct {
        // Deliberately `var`. A `const` here is merged with every other
        // zero-valued constant byte in optimized builds, which collapses every
        // component type onto one id; distinct mutable globals cannot share an
        // address. Never read or written — only its address is meaningful.
        var marker: u8 = 0;
        comptime {
            _ = T; // keeps this struct distinct per T
        }
    };
    return &Holder.marker;
}

/// A `*Pool(T)` with the type argument erased, plus the two operations the
/// world needs to perform without knowing T.
const ErasedPool = struct {
    ptr: *anyopaque,
    destroyFn: *const fn (*anyopaque, Allocator) void,
    removeFn: *const fn (*anyopaque, Entity) bool,

    fn of(comptime T: type, p: *Pool(T)) ErasedPool {
        const impl = struct {
            fn destroyFn(ptr: *anyopaque, gpa: Allocator) void {
                const self: *Pool(T) = @ptrCast(@alignCast(ptr));
                self.deinit(gpa);
                gpa.destroy(self);
            }
            fn removeFn(ptr: *anyopaque, e: Entity) bool {
                const self: *Pool(T) = @ptrCast(@alignCast(ptr));
                return self.remove(e);
            }
        };
        return .{ .ptr = p, .destroyFn = impl.destroyFn, .removeFn = impl.removeFn };
    }
};

pub const World = struct {
    gpa: Allocator,
    entities: Entities = .empty,
    /// Pools are heap-allocated individually so their addresses survive the
    /// map rehashing when a new component type is registered.
    pools: std.AutoHashMapUnmanaged(TypeId, ErasedPool) = .empty,

    pub fn init(gpa: Allocator) World {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *World) void {
        var it = self.pools.valueIterator();
        while (it.next()) |erased| erased.destroyFn(erased.ptr, self.gpa);
        self.pools.deinit(self.gpa);
        self.entities.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn create(self: *World) Allocator.Error!Entity {
        return self.entities.create(self.gpa);
    }

    /// Clears `e` from every pool and frees its slot. False if already dead.
    pub fn destroy(self: *World, e: Entity) bool {
        if (!self.entities.isAlive(e)) return false;
        // Pools first: once the generation is bumped, they can't find `e`.
        var it = self.pools.valueIterator();
        while (it.next()) |erased| _ = erased.removeFn(erased.ptr, e);
        return self.entities.destroy(e);
    }

    pub fn isAlive(self: World, e: Entity) bool {
        return self.entities.isAlive(e);
    }

    pub fn alive(self: World) u32 {
        return self.entities.live;
    }

    /// Adds `value` to `e`, or overwrites the existing component of that type.
    pub fn add(self: *World, e: Entity, value: anytype) Allocator.Error!*@TypeOf(value) {
        const T = @TypeOf(value);
        std.debug.assert(self.isAlive(e));
        const p = try self.ensurePool(T);
        return p.put(self.gpa, e, value);
    }

    /// Returns false if `e` had no component of type `T`.
    pub fn remove(self: *World, comptime T: type, e: Entity) bool {
        const p = self.pool(T) orelse return false;
        return p.remove(e);
    }

    /// Null if `e` is dead or has no `T`. Invalidated by any structural change
    /// to `T`'s pool — never hold one across a frame boundary.
    pub fn get(self: World, comptime T: type, e: Entity) ?*T {
        const p = self.pool(T) orelse return null;
        return p.get(e);
    }

    pub fn has(self: World, comptime T: type, e: Entity) bool {
        const p = self.pool(T) orelse return false;
        return p.contains(e);
    }

    pub fn count(self: World, comptime T: type) usize {
        const p = self.pool(T) orelse return 0;
        return p.len();
    }

    /// The pool for `T`, or null if no `T` has ever been added.
    ///
    /// Its `entities()` and `values()` slices are the contiguous fast path for
    /// systems that iterate a single component type.
    pub fn pool(self: World, comptime T: type) ?*Pool(T) {
        const erased = self.pools.get(typeId(T)) orelse return null;
        return @ptrCast(@alignCast(erased.ptr));
    }

    fn ensurePool(self: *World, comptime T: type) Allocator.Error!*Pool(T) {
        const gop = try self.pools.getOrPut(self.gpa, typeId(T));
        if (!gop.found_existing) {
            const p = self.gpa.create(Pool(T)) catch |err| {
                _ = self.pools.remove(typeId(T));
                return err;
            };
            p.* = .empty;
            gop.value_ptr.* = .of(T, p);
        }
        return @ptrCast(@alignCast(gop.value_ptr.ptr));
    }

    /// A join over the given component types, e.g. `world.view(.{ Transform, Sprite })`.
    ///
    /// Cheap to build — it resolves pool pointers and nothing else — so build
    /// one per system per frame rather than caching it.
    pub fn view(self: World, comptime types: anytype) View(types) {
        var pools: [types.len]?*anyopaque = undefined;
        inline for (0..types.len) |i| {
            pools[i] = if (self.pools.get(typeId(types[i]))) |erased| erased.ptr else null;
        }
        return .{ .pools = pools };
    }
};

/// A join over a tuple of component types.
///
/// Iteration walks the smallest member pool's dense handle array and probes the
/// rest, so cost scales with the smallest set rather than the largest.
pub fn View(comptime types: anytype) type {
    const n = types.len;

    return struct {
        pools: [n]?*anyopaque,

        const Self = @This();

        pub const Item = struct {
            entity: Entity,
            ptrs: [n]*anyopaque,

            /// `T` must be one of the view's types, or this fails to compile.
            pub fn get(item: Item, comptime T: type) *T {
                return @ptrCast(@alignCast(item.ptrs[comptime indexOf(T)]));
            }
        };

        fn indexOf(comptime T: type) usize {
            inline for (0..n) |i| {
                if (types[i] == T) return i;
            }
            @compileError("view has no component " ++ @typeName(T));
        }

        fn poolAt(self: Self, comptime i: usize) ?*Pool(types[i]) {
            return @ptrCast(@alignCast(self.pools[i] orelse return null));
        }

        /// Dense handles of the smallest member pool. Empty if any is absent,
        /// since an absent pool means the join matches nothing.
        fn driver(self: Self) []const Entity {
            var best: []const Entity = &.{};
            var chosen = false;
            inline for (0..n) |i| {
                const p = self.poolAt(i) orelse return &.{};
                const ents = p.entities();
                if (!chosen or ents.len < best.len) {
                    best = ents;
                    chosen = true;
                }
            }
            return best;
        }

        fn resolve(self: Self, e: Entity) ?Item {
            var ptrs: [n]*anyopaque = undefined;
            inline for (0..n) |i| {
                const p = self.poolAt(i) orelse return null;
                ptrs[i] = p.get(e) orelse return null;
            }
            return .{ .entity = e, .ptrs = ptrs };
        }

        pub fn iterator(self: Self) Iterator {
            const dense = self.driver();
            return .{ .view = self, .dense = dense, .cursor = dense.len };
        }

        pub const Iterator = struct {
            view: Self,
            dense: []const Entity,
            cursor: usize,

            /// Walks back to front. That makes it safe to remove components
            /// from the entity just yielded — swap-pop moves the back element
            /// into a position the cursor has already passed. Every other
            /// structural change during iteration must go through the command
            /// buffer.
            pub fn next(it: *Iterator) ?Item {
                while (it.cursor > 0) {
                    it.cursor -= 1;
                    if (it.view.resolve(it.dense[it.cursor])) |found| return found;
                }
                return null;
            }
        };
    };
}

const testing = std.testing;

const Position = struct { x: f32, y: f32 };
const Velocity = struct { dx: f32, dy: f32 };
const Health = struct { hp: u32 };

test "type ids are distinct, including for same-layout types" {
    const A = struct { x: f32, y: f32 };
    const B = struct { x: f32, y: f32 };

    const ids = [_]TypeId{
        typeId(Position), typeId(Velocity), typeId(Health),
        typeId(A),        typeId(B),        typeId(u32),
        typeId(i32),      typeId(struct {}),
    };
    for (ids, 0..) |a, i| {
        for (ids[i + 1 ..]) |b| try testing.expect(a != b);
    }
    // Stable across calls.
    try testing.expectEqual(typeId(Position), typeId(Position));
}

test "add, get, has, remove" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    try testing.expect(!world.has(Position, e));
    try testing.expect(world.get(Position, e) == null);

    _ = try world.add(e, Position{ .x = 1, .y = 2 });
    try testing.expect(world.has(Position, e));
    try testing.expectEqual(@as(f32, 1), world.get(Position, e).?.x);

    // Mutation through the returned pointer sticks.
    world.get(Position, e).?.x = 9;
    try testing.expectEqual(@as(f32, 9), world.get(Position, e).?.x);

    try testing.expect(world.remove(Position, e));
    try testing.expect(!world.remove(Position, e));
    try testing.expect(!world.has(Position, e));
}

test "removing an unregistered component type is a no-op" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    try testing.expect(!world.remove(Health, e));
    try testing.expectEqual(@as(usize, 0), world.count(Health));
    try testing.expect(world.pool(Health) == null);
}

test "destroy clears the entity from every pool" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const a = try world.create();
    const b = try world.create();
    for ([_]Entity{ a, b }) |e| {
        _ = try world.add(e, Position{ .x = 0, .y = 0 });
        _ = try world.add(e, Health{ .hp = 100 });
    }

    try testing.expect(world.destroy(a));
    try testing.expect(!world.isAlive(a));
    try testing.expectEqual(@as(usize, 1), world.count(Position));
    try testing.expectEqual(@as(usize, 1), world.count(Health));
    try testing.expect(world.get(Position, a) == null);
    try testing.expect(world.has(Position, b));

    try testing.expect(!world.destroy(a));
}

test "a recycled slot starts with no components" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const old = try world.create();
    _ = try world.add(old, Health{ .hp = 42 });
    try testing.expect(world.destroy(old));

    const recycled = try world.create();
    try testing.expectEqual(old.index(), recycled.index());
    try testing.expect(!world.has(Health, recycled));
    try testing.expect(world.get(Health, old) == null);
}

test "pool pointers survive registering another component type" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const p = (try world.add(e, Position{ .x = 3, .y = 4 }));
    const pool_before = world.pool(Position).?;

    // Enough new types to force the pool map to rehash.
    _ = try world.add(e, Health{ .hp = 1 });
    _ = try world.add(e, Velocity{ .dx = 0, .dy = 0 });
    _ = try world.add(e, [4]u8{ 0, 0, 0, 0 });
    _ = try world.add(e, @as(u64, 7));
    _ = try world.add(e, @as(i16, -1));

    try testing.expectEqual(pool_before, world.pool(Position).?);
    try testing.expectEqual(@as(f32, 3), p.x);
    try testing.expectEqual(@as(f32, 3), world.get(Position, e).?.x);
}

test "single-type iteration is contiguous over the pool slices" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    for (0..5) |i| {
        const e = try world.create();
        _ = try world.add(e, Health{ .hp = @intCast(i) });
    }

    var total: u32 = 0;
    for (world.pool(Health).?.values()) |*h| {
        total += h.hp;
        h.hp += 1;
    }
    try testing.expectEqual(@as(u32, 0 + 1 + 2 + 3 + 4), total);
    try testing.expectEqual(@as(usize, 5), world.pool(Health).?.entities().len);

    var after: u32 = 0;
    for (world.pool(Health).?.values()) |h| after += h.hp;
    try testing.expectEqual(total + 5, after);
}

test "a view yields only entities holding every component" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const both = try world.create();
    _ = try world.add(both, Position{ .x = 1, .y = 1 });
    _ = try world.add(both, Velocity{ .dx = 2, .dy = 3 });

    const pos_only = try world.create();
    _ = try world.add(pos_only, Position{ .x = 5, .y = 5 });

    const vel_only = try world.create();
    _ = try world.add(vel_only, Velocity{ .dx = 9, .dy = 9 });

    var seen: usize = 0;
    var it = world.view(.{ Position, Velocity }).iterator();
    while (it.next()) |item| {
        seen += 1;
        try testing.expectEqual(both, item.entity);
        const p = item.get(Position);
        const v = item.get(Velocity);
        p.x += v.dx;
        p.y += v.dy;
    }
    try testing.expectEqual(@as(usize, 1), seen);
    try testing.expectEqual(@as(f32, 3), world.get(Position, both).?.x);
    try testing.expectEqual(@as(f32, 4), world.get(Position, both).?.y);
    try testing.expectEqual(@as(f32, 5), world.get(Position, pos_only).?.x);
}

test "a view is driven by its smallest pool" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    var tagged: [3]Entity = undefined;
    for (0..64) |i| {
        const e = try world.create();
        _ = try world.add(e, Position{ .x = @floatFromInt(i), .y = 0 });
        if (i % 24 == 0) {
            _ = try world.add(e, Health{ .hp = @intCast(i) });
            tagged[i / 24] = e;
        }
    }
    try testing.expectEqual(@as(usize, 64), world.count(Position));
    try testing.expectEqual(@as(usize, 3), world.count(Health));

    const v = world.view(.{ Position, Health });
    try testing.expectEqual(@as(usize, 3), v.driver().len);

    var seen: usize = 0;
    var it = v.iterator();
    while (it.next()) |item| {
        seen += 1;
        try testing.expectEqual(@as(f32, @floatFromInt(item.get(Health).hp)), item.get(Position).x);
    }
    try testing.expectEqual(@as(usize, 3), seen);
}

test "a view over an unregistered type is empty" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    _ = try world.add(e, Position{ .x = 0, .y = 0 });

    var it = world.view(.{ Position, Velocity }).iterator();
    try testing.expect(it.next() == null);
}

test "reverse iteration allows removing the component just yielded" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    for (0..16) |i| {
        const e = try world.create();
        _ = try world.add(e, Health{ .hp = @intCast(i) });
    }

    var seen: usize = 0;
    var it = world.view(.{Health}).iterator();
    while (it.next()) |item| {
        seen += 1;
        if (item.get(Health).hp % 2 == 0) _ = world.remove(Health, item.entity);
    }

    // Every entity was visited exactly once despite the removals.
    try testing.expectEqual(@as(usize, 16), seen);
    try testing.expectEqual(@as(usize, 8), world.count(Health));
    for (world.pool(Health).?.values()) |h| {
        try testing.expect(h.hp % 2 == 1);
    }
}

test "many entities survive interleaved create, add, and destroy" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    var live: std.ArrayList(Entity) = .empty;
    defer live.deinit(testing.allocator);

    var prng: std.Random.DefaultPrng = .init(0x5721A7A);
    const rand = prng.random();

    for (0..4000) |_| {
        if (live.items.len > 0 and rand.boolean()) {
            const i = rand.uintLessThan(usize, live.items.len);
            const e = live.swapRemove(i);
            try testing.expect(world.destroy(e));
        } else {
            const e = try world.create();
            _ = try world.add(e, Position{ .x = @floatFromInt(e.index()), .y = 0 });
            if (rand.boolean()) _ = try world.add(e, Health{ .hp = e.index() });
            try live.append(testing.allocator, e);
        }
    }

    try testing.expectEqual(@as(u32, @intCast(live.items.len)), world.alive());
    try testing.expectEqual(live.items.len, world.count(Position));

    for (live.items) |e| {
        try testing.expect(world.isAlive(e));
        try testing.expectEqual(@as(f32, @floatFromInt(e.index())), world.get(Position, e).?.x);
    }

    var it = world.view(.{ Position, Health }).iterator();
    while (it.next()) |item| {
        try testing.expect(world.isAlive(item.entity));
        try testing.expectEqual(item.entity.index(), item.get(Health).hp);
    }
}
