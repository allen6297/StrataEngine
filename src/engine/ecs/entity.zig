//! Entity handles and the slot allocator behind them.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A generational handle: a 32-bit slot index plus a 32-bit generation.
///
/// The generation is what makes a freed slot distinguishable from a live one.
/// Destroying an entity bumps its slot's generation immediately, so every
/// outstanding handle to it compares unequal from that moment on.
///
/// Handles are the only stable reference to an entity. Dense positions inside
/// a component pool are not — removal swap-pops, so a position recorded on one
/// frame may name a different entity on the next.
pub const Entity = enum(u64) {
    /// The null handle. Never returned by `Entities.create`.
    none = std.math.maxInt(u64),
    _,

    pub fn init(slot: u32, gen: u32) Entity {
        return @enumFromInt(@as(u64, gen) << 32 | slot);
    }

    pub fn index(e: Entity) u32 {
        return @truncate(@intFromEnum(e));
    }

    pub fn generation(e: Entity) u32 {
        return @intCast(@intFromEnum(e) >> 32);
    }

    pub fn format(e: Entity, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (e == .none) return w.writeAll("Entity(none)");
        try w.print("Entity({d}v{d})", .{ e.index(), e.generation() });
    }
};

/// Allocates and recycles entity slots.
///
/// Free slots are threaded into an intrusive list through `Slot.next_free`,
/// which keeps `destroy` infallible — it never has to allocate.
pub const Entities = struct {
    slots: std.ArrayList(Slot) = .empty,
    free_head: u32 = no_slot,
    live: u32 = 0,

    const no_slot: u32 = std.math.maxInt(u32);

    const Slot = struct {
        generation: u32,
        next_free: u32,
    };

    pub const empty: Entities = .{};

    pub fn deinit(self: *Entities, gpa: Allocator) void {
        self.slots.deinit(gpa);
        self.* = undefined;
    }

    pub fn create(self: *Entities, gpa: Allocator) Allocator.Error!Entity {
        if (self.free_head != no_slot) {
            const slot = self.free_head;
            self.free_head = self.slots.items[slot].next_free;
            self.live += 1;
            return .init(slot, self.slots.items[slot].generation);
        }

        const slot: u32 = @intCast(self.slots.items.len);
        try self.slots.append(gpa, .{ .generation = 0, .next_free = no_slot });
        self.live += 1;
        return .init(slot, 0);
    }

    pub fn isAlive(self: Entities, e: Entity) bool {
        const slot = e.index();
        if (slot >= self.slots.items.len) return false;
        return self.slots.items[slot].generation == e.generation();
    }

    /// Frees `e`'s slot. Returns false if `e` was already dead.
    ///
    /// Callers are responsible for clearing `e` out of component pools first;
    /// once the generation is bumped, pool lookups can no longer find it.
    pub fn destroy(self: *Entities, e: Entity) bool {
        if (!self.isAlive(e)) return false;
        const slot = e.index();
        // Wraps after 2^32 recycles of one slot, at which point a handle that
        // old aliasing a live entity is the least of anyone's problems.
        self.slots.items[slot].generation +%= 1;
        self.slots.items[slot].next_free = self.free_head;
        self.free_head = slot;
        self.live -= 1;
        return true;
    }
};

test "handle round-trips index and generation" {
    const e: Entity = .init(7, 3);
    try std.testing.expectEqual(@as(u32, 7), e.index());
    try std.testing.expectEqual(@as(u32, 3), e.generation());
    try std.testing.expect(e != .none);
}

test "slots are recycled with a bumped generation" {
    const gpa = std.testing.allocator;
    var entities: Entities = .empty;
    defer entities.deinit(gpa);

    const a = try entities.create(gpa);
    const b = try entities.create(gpa);
    try std.testing.expectEqual(@as(u32, 2), entities.live);

    try std.testing.expect(entities.destroy(a));
    try std.testing.expect(!entities.isAlive(a));
    try std.testing.expect(entities.isAlive(b));

    // The next create reuses a's slot, but not its handle.
    const c = try entities.create(gpa);
    try std.testing.expectEqual(a.index(), c.index());
    try std.testing.expect(c != a);
    try std.testing.expect(entities.isAlive(c));
    try std.testing.expect(!entities.isAlive(a));
    try std.testing.expectEqual(@as(usize, 2), entities.slots.items.len);
}

test "destroying a stale handle is a no-op" {
    const gpa = std.testing.allocator;
    var entities: Entities = .empty;
    defer entities.deinit(gpa);

    const a = try entities.create(gpa);
    try std.testing.expect(entities.destroy(a));
    try std.testing.expect(!entities.destroy(a));

    const b = try entities.create(gpa);
    try std.testing.expect(!entities.destroy(a)); // must not free b's slot
    try std.testing.expect(entities.isAlive(b));
    try std.testing.expectEqual(@as(u32, 1), entities.live);
}

test "the null handle is never alive" {
    const gpa = std.testing.allocator;
    var entities: Entities = .empty;
    defer entities.deinit(gpa);

    _ = try entities.create(gpa);
    try std.testing.expect(!entities.isAlive(.none));
}
