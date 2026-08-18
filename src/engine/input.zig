//! Named input actions.
//!
//! A game asks "is jump held", not "is the space bar held". The indirection is
//! the whole point: rebinding, several keys for one action, and a gamepad
//! later all become changes to a map rather than changes to gameplay code.
//!
//! Actions are looked up by name because that is what a script can say. A
//! comptime enum would be faster and would rule out typos, but it would also
//! mean a project could not add an action without rebuilding the engine, which
//! is the wrong trade for something polled a few dozen times a frame.
//!
//! Held state comes from the keyboard directly rather than from accumulated
//! events. Edges — pressed and released this frame — are derived by comparing
//! against the previous frame, which is the one thing events would give for
//! free and is cheap to reconstruct.

const std = @import("std");
const Allocator = std.mem.Allocator;

const platform = @import("platform.zig");

/// How many keys one action may be bound to.
///
/// Four covers the usual cases — arrow key plus WASD plus a numpad key — and
/// keeping it fixed means a binding is plain data with no allocation per
/// action.
pub const max_bindings = 4;

pub const Action = struct {
    name: []const u8,
    /// SDL key names ("Left", "Space", "A"). Names rather than an enum so a
    /// project can bind any key without the engine enumerating the keyboard.
    keys: [max_bindings][]const u8 = @splat(""),
    key_count: u8 = 0,

    pub fn bind(name: []const u8, keys: []const []const u8) Action {
        std.debug.assert(keys.len <= max_bindings);
        var action: Action = .{ .name = name, .key_count = @intCast(keys.len) };
        for (keys, 0..) |key, i| action.keys[i] = key;
        return action;
    }
};

/// The default bindings a project starts with.
///
/// Present so a scene works before anyone has configured anything — an engine
/// where nothing responds until you write a config file is worse at the moment
/// you most want feedback.
pub const default_actions = [_]Action{
    .bind("move_left", &.{ "Left", "A" }),
    .bind("move_right", &.{ "Right", "D" }),
    .bind("move_up", &.{ "Up", "W" }),
    .bind("move_down", &.{ "Down", "S" }),
    .bind("jump", &.{ "Space", "Z" }),
};

/// Where held-key state comes from. Swapped out in tests, which have no
/// keyboard and no SDL video subsystem.
pub const Keyboard = struct {
    ctx: ?*anyopaque = null,
    isDown: *const fn (ctx: ?*anyopaque, key: [:0]const u8) bool,

    pub const system: Keyboard = .{ .isDown = systemIsDown };

    fn systemIsDown(ctx: ?*anyopaque, key: [:0]const u8) bool {
        _ = ctx;
        return platform.isKeyDownNamed(key);
    }
};

pub const Map = struct {
    gpa: Allocator,
    actions: std.ArrayList(Action) = .empty,
    keyboard: Keyboard = .system,

    /// One bit per action, indexed the same as `actions`.
    held: std.DynamicBitSetUnmanaged = .{},
    previous: std.DynamicBitSetUnmanaged = .{},

    pub fn init(gpa: Allocator) Map {
        return .{ .gpa = gpa };
    }

    /// A map with the default bindings already in it.
    pub fn withDefaults(gpa: Allocator) Allocator.Error!Map {
        var self: Map = .init(gpa);
        errdefer self.deinit();
        for (default_actions) |action| try self.add(action);
        return self;
    }

    pub fn deinit(self: *Map) void {
        self.actions.deinit(self.gpa);
        self.held.deinit(self.gpa);
        self.previous.deinit(self.gpa);
        self.* = undefined;
    }

    /// Adds an action, or replaces the bindings of one with the same name.
    ///
    /// Replacing rather than duplicating, because a project overriding a
    /// default binding should end up with one action, not two that disagree.
    pub fn add(self: *Map, action: Action) Allocator.Error!void {
        if (self.index(action.name)) |i| {
            self.actions.items[i] = action;
            return;
        }
        try self.actions.append(self.gpa, action);
        try self.held.resize(self.gpa, self.actions.items.len, false);
        try self.previous.resize(self.gpa, self.actions.items.len, false);
    }

    pub fn index(self: *const Map, name: []const u8) ?usize {
        for (self.actions.items, 0..) |action, i| {
            if (std.mem.eql(u8, action.name, name)) return i;
        }
        return null;
    }

    /// Samples the keyboard. Call once per frame, before anything asks.
    pub fn poll(self: *Map) void {
        // Swapping rather than copying: the bit sets are the same size and
        // this frame's answers become next frame's history.
        std.mem.swap(std.DynamicBitSetUnmanaged, &self.held, &self.previous);

        for (self.actions.items, 0..) |action, i| {
            var down = false;
            for (action.keys[0..action.key_count]) |key| {
                // The keyboard wants a sentinel-terminated name and bindings
                // are ordinary slices, so this copies into a small buffer
                // rather than requiring every binding to be a literal.
                var buffer: [64]u8 = undefined;
                if (key.len >= buffer.len) continue;
                @memcpy(buffer[0..key.len], key);
                buffer[key.len] = 0;
                if (self.keyboard.isDown(self.keyboard.ctx, buffer[0..key.len :0])) {
                    down = true;
                    break;
                }
            }
            self.held.setValue(i, down);
        }
    }

    /// Whether the action is held right now. Unknown names are simply not
    /// held: a typo in a script should not stop the frame.
    pub fn isDown(self: *const Map, name: []const u8) bool {
        const i = self.index(name) orelse return false;
        return self.held.isSet(i);
    }

    /// Whether the action went down this frame.
    pub fn justPressed(self: *const Map, name: []const u8) bool {
        const i = self.index(name) orelse return false;
        return self.held.isSet(i) and !self.previous.isSet(i);
    }

    pub fn justReleased(self: *const Map, name: []const u8) bool {
        const i = self.index(name) orelse return false;
        return !self.held.isSet(i) and self.previous.isSet(i);
    }

    /// `positive` minus `negative`, as -1, 0 or 1.
    ///
    /// Movement wants an axis, and writing the subtraction at every call site
    /// is where sign mistakes come from.
    pub fn axis(self: *const Map, negative: []const u8, positive: []const u8) f32 {
        const a: f32 = if (self.isDown(positive)) 1 else 0;
        const b: f32 = if (self.isDown(negative)) 1 else 0;
        return a - b;
    }
};

const testing = std.testing;

/// A keyboard whose held keys are whatever the test says they are.
const FakeKeyboard = struct {
    down: []const []const u8 = &.{},

    fn keyboard(self: *const FakeKeyboard) Keyboard {
        return .{ .ctx = @constCast(self), .isDown = isDown };
    }

    fn isDown(ctx: ?*anyopaque, key: [:0]const u8) bool {
        const self: *const FakeKeyboard = @ptrCast(@alignCast(ctx.?));
        for (self.down) |held| {
            if (std.mem.eql(u8, held, key)) return true;
        }
        return false;
    }
};

test "an action is held when any of its keys is" {
    var map: Map = try .withDefaults(testing.allocator);
    defer map.deinit();

    var keys: FakeKeyboard = .{};
    map.keyboard = keys.keyboard();

    keys.down = &.{"Left"};
    map.poll();
    try testing.expect(map.isDown("move_left"));
    try testing.expect(!map.isDown("move_right"));

    // The alternate binding for the same action.
    keys.down = &.{"A"};
    map.poll();
    try testing.expect(map.isDown("move_left"));
}

test "pressed and released are edges, not states" {
    var map: Map = try .withDefaults(testing.allocator);
    defer map.deinit();

    var keys: FakeKeyboard = .{};
    map.keyboard = keys.keyboard();

    keys.down = &.{"Space"};
    map.poll();
    try testing.expect(map.justPressed("jump"));
    try testing.expect(map.isDown("jump"));

    // Still held, but no longer a press — the difference between a jump and
    // hovering.
    map.poll();
    try testing.expect(!map.justPressed("jump"));
    try testing.expect(map.isDown("jump"));

    keys.down = &.{};
    map.poll();
    try testing.expect(map.justReleased("jump"));
    try testing.expect(!map.isDown("jump"));

    map.poll();
    try testing.expect(!map.justReleased("jump"));
}

test "an axis subtracts one action from the other" {
    var map: Map = try .withDefaults(testing.allocator);
    defer map.deinit();

    var keys: FakeKeyboard = .{};
    map.keyboard = keys.keyboard();

    keys.down = &.{"Right"};
    map.poll();
    try testing.expectEqual(@as(f32, 1), map.axis("move_left", "move_right"));

    keys.down = &.{"Left"};
    map.poll();
    try testing.expectEqual(@as(f32, -1), map.axis("move_left", "move_right"));

    // Both at once cancel rather than picking a winner, which is what stops a
    // character drifting when someone leans on the keyboard.
    keys.down = &.{ "Left", "Right" };
    map.poll();
    try testing.expectEqual(@as(f32, 0), map.axis("move_left", "move_right"));
}

test "rebinding replaces an action rather than adding a second" {
    var map: Map = try .withDefaults(testing.allocator);
    defer map.deinit();

    const before = map.actions.items.len;
    try map.add(.bind("jump", &.{"X"}));
    try testing.expectEqual(before, map.actions.items.len);

    var keys: FakeKeyboard = .{ .down = &.{"Space"} };
    map.keyboard = keys.keyboard();
    map.poll();
    // The old binding is gone, not merely shadowed.
    try testing.expect(!map.isDown("jump"));

    keys.down = &.{"X"};
    map.poll();
    try testing.expect(map.isDown("jump"));
}

test "an unknown action is quiet rather than fatal" {
    var map: Map = try .withDefaults(testing.allocator);
    defer map.deinit();
    map.poll();

    // A typo in a script must not take the frame down.
    try testing.expect(!map.isDown("teleport"));
    try testing.expect(!map.justPressed("teleport"));
    try testing.expect(!map.justReleased("teleport"));
    try testing.expectEqual(@as(f32, 0), map.axis("nope", "also_nope"));
}

test "a map with no actions polls without complaint" {
    var map: Map = .init(testing.allocator);
    defer map.deinit();
    map.poll();
    try testing.expect(!map.isDown("anything"));
}
