//! A character driven by named input actions.
//!
//! Deliberately a component plus a plain function rather than something
//! scripted: it has to work in the default build, which may have no scripting
//! at all. The same operations are exposed to scripts as host functions, so a
//! project can replace this with its own controller without the engine caring
//! which one is driving.
//!
//! Movement sets velocity rather than applying force. A force gives a
//! character that accelerates like a crate — technically correct and awful to
//! play. Setting horizontal velocity directly and leaving the vertical
//! component to gravity is the standard platformer compromise, and it is why
//! this is a separate system rather than something physics does.

const std = @import("std");

const ecs = @import("ecs.zig");
const input = @import("input.zig");
const math = @import("math.zig");
const physics = @import("physics.zig");

const World = ecs.World;
const Vec2 = math.Vec2;

pub const CharacterBody2D = struct {
    pub const component_name = "character2d";
    /// Recomputed every frame from contact normals, so writing it into a
    /// scene file would be noise.
    pub const skip_fields = .{"on_floor"};

    /// Scene units per second.
    speed: f32 = 260,
    /// Upward speed applied on a jump. Independent of `speed` because
    /// horizontal and vertical movement are tuned separately in practice.
    jump_speed: f32 = 620,
    /// Action names, so a project can point a character at its own bindings
    /// without recompiling.
    left_action: []const u8 = "move_left",
    right_action: []const u8 = "move_right",
    jump_action: []const u8 = "jump",
    /// How long after leaving a ledge a jump still works. Almost every
    /// platformer has this; without it a jump pressed a frame too late is
    /// silently dropped and the controls feel broken rather than strict.
    coyote_time: f32 = 0.1,

    /// Whether the character was standing on something this frame.
    on_floor: bool = false,
    /// Seconds left of the coyote window. Not serialised for the same reason
    /// `on_floor` is not.
    coyote_left: f32 = 0,
};

/// Advances every character by one frame.
///
/// Runs before `app.step`, like scripts do: it is a system, and its effect has
/// to be visible to the physics tick that follows in the same frame.
pub fn step(world: *World, server: *physics.Server2D, actions: *const input.Map, dt: f32) void {
    const pool = world.pool(CharacterBody2D) orelse return;

    for (pool.entities(), 0..) |e, i| {
        const character = &pool.values()[i];
        const body = world.get(physics.RigidBody2D, e) orelse continue;

        character.on_floor = server.isOnFloor(body);
        character.coyote_left = if (character.on_floor)
            character.coyote_time
        else
            @max(0, character.coyote_left - dt);

        var velocity = server.velocity(body);
        velocity.x = actions.axis(character.left_action, character.right_action) * character.speed;

        // Only on the press. Holding the key would otherwise re-apply the jump
        // on every frame the character is still touching the ground, which
        // reads as a much higher jump than the number says.
        if (actions.justPressed(character.jump_action) and character.coyote_left > 0) {
            velocity.y = -character.jump_speed;
            character.coyote_left = 0;
        }

        server.setVelocity(body, velocity);
    }
}

const testing = std.testing;
const scene = @import("scene.zig");
const Transform2D = scene.Transform2D;

/// A keyboard the test drives directly.
const FakeKeyboard = struct {
    down: []const []const u8 = &.{},

    fn keyboard(self: *const FakeKeyboard) input.Keyboard {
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

const Fixture = struct {
    gpa: std.mem.Allocator,
    world: World,
    tree: scene.Hierarchy,
    server: physics.Server2D,
    actions: input.Map,
    keys: FakeKeyboard = .{},

    fn init(gpa: std.mem.Allocator) !Fixture {
        var self: Fixture = .{
            .gpa = gpa,
            .world = .init(gpa),
            .tree = .empty,
            .server = .init(.{}),
            .actions = try .withDefaults(gpa),
        };
        self.server.collectContacts(gpa);
        return self;
    }

    fn wire(self: *Fixture) void {
        self.actions.keyboard = self.keys.keyboard();
    }

    fn deinit(self: *Fixture) void {
        self.actions.deinit();
        self.server.deinit();
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn character(self: *Fixture, at: Vec2) !ecs.Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform2D{ .position = at });
        // Fixed rotation, or the character tips over the first time it lands.
        _ = try self.world.add(e, physics.RigidBody2D{ .fixed_rotation = true });
        _ = try self.world.add(e, physics.CollisionShape2D{ .size = .init(32, 48) });
        _ = try self.world.add(e, CharacterBody2D{});
        return e;
    }

    fn floor(self: *Fixture, at: Vec2) !ecs.Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform2D{ .position = at });
        _ = try self.world.add(e, physics.RigidBody2D{ .body_type = .static });
        _ = try self.world.add(e, physics.CollisionShape2D{ .size = .init(2000, 40) });
        return e;
    }

    /// One frame: sample input, run the controller, tick physics.
    fn frame(self: *Fixture) void {
        const dt = 1.0 / 60.0;
        self.tree.refresh(&self.world, self.gpa) catch unreachable;
        scene.propagate2D(&self.tree, &self.world);
        self.server.sync(&self.world);
        self.server.beginFrame();
        self.actions.poll();
        step(&self.world, &self.server, &self.actions, dt);
        self.server.step(&self.world, dt);
    }

    fn frames(self: *Fixture, n: usize) void {
        for (0..n) |_| self.frame();
    }
};

test "a character walks in the direction it is told" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    f.wire();

    const hero = try f.character(.init(0, 0));
    _ = try f.floor(.init(0, 200));

    f.frames(60);
    const settled = f.world.get(Transform2D, hero).?.position.x;

    f.keys.down = &.{"Right"};
    f.frames(60);
    const right = f.world.get(Transform2D, hero).?.position.x;
    try testing.expect(right > settled + 100);

    f.keys.down = &.{"Left"};
    f.frames(60);
    try testing.expect(f.world.get(Transform2D, hero).?.position.x < right - 100);
}

test "releasing the key stops the character" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    f.wire();

    const hero = try f.character(.init(0, 0));
    _ = try f.floor(.init(0, 200));

    f.keys.down = &.{"Right"};
    f.frames(60);

    // Velocity is set rather than accumulated, so letting go stops rather than
    // coasting. That is the point of driving velocity instead of force.
    f.keys.down = &.{};
    f.frames(2);
    const after_release = f.world.get(Transform2D, hero).?.position.x;
    f.frames(30);
    try testing.expectApproxEqAbs(after_release, f.world.get(Transform2D, hero).?.position.x, 1);
}

test "a character jumps from the ground" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    f.wire();

    const hero = try f.character(.init(0, 0));
    _ = try f.floor(.init(0, 200));

    f.frames(90);
    const grounded = f.world.get(Transform2D, hero).?.position.y;
    try testing.expect(f.world.get(CharacterBody2D, hero).?.on_floor);

    f.keys.down = &.{"Space"};
    f.frames(20);
    try testing.expect(f.world.get(Transform2D, hero).?.position.y < grounded - 60);
    try testing.expect(!f.world.get(CharacterBody2D, hero).?.on_floor);

    // And it comes back down rather than floating.
    f.keys.down = &.{};
    f.frames(120);
    try testing.expectApproxEqAbs(grounded, f.world.get(Transform2D, hero).?.position.y, 5);
    try testing.expect(f.world.get(CharacterBody2D, hero).?.on_floor);
}

test "a second jump in mid-air does nothing" {
    const gpa = testing.allocator;

    // Two identical runs; one presses jump again while airborne. If the
    // ground check were missing, that press would add to the first jump and
    // the character would reach higher.
    var once: Fixture = try .init(gpa);
    defer once.deinit();
    once.wire();
    var twice: Fixture = try .init(gpa);
    defer twice.deinit();
    twice.wire();

    const a = try once.character(.init(0, 0));
    _ = try once.floor(.init(0, 200));
    const b = try twice.character(.init(0, 0));
    _ = try twice.floor(.init(0, 200));

    once.frames(90);
    twice.frames(90);

    for ([_]*Fixture{ &once, &twice }) |f| {
        f.keys.down = &.{"Space"};
        f.frames(1);
        f.keys.down = &.{};
        f.frames(20);
    }

    // Well past the coyote window by now: a fresh press edge, in the air.
    twice.keys.down = &.{"Space"};
    twice.frames(1);
    twice.keys.down = &.{};

    var peak_a: f32 = 0;
    var peak_b: f32 = 0;
    for (0..40) |_| {
        once.frame();
        twice.frame();
        peak_a = @min(peak_a, once.world.get(Transform2D, a).?.position.y);
        peak_b = @min(peak_b, twice.world.get(Transform2D, b).?.position.y);
    }
    try testing.expectApproxEqAbs(peak_a, peak_b, 2);
}

test "holding jump does not stack into a higher one" {
    const gpa = testing.allocator;

    var tapped: Fixture = try .init(gpa);
    defer tapped.deinit();
    tapped.wire();
    var held: Fixture = try .init(gpa);
    defer held.deinit();
    held.wire();

    const a = try tapped.character(.init(0, 0));
    _ = try tapped.floor(.init(0, 200));
    const b = try held.character(.init(0, 0));
    _ = try held.floor(.init(0, 200));

    tapped.frames(90);
    held.frames(90);

    // One applies the jump on the press only; the other would re-apply it on
    // every grounded frame if the edge check were missing.
    tapped.keys.down = &.{"Space"};
    tapped.frames(1);
    tapped.keys.down = &.{};
    tapped.frames(20);

    held.keys.down = &.{"Space"};
    held.frames(21);

    const tapped_y = tapped.world.get(Transform2D, a).?.position.y;
    const held_y = held.world.get(Transform2D, b).?.position.y;
    try testing.expectApproxEqAbs(tapped_y, held_y, 5);
}

test "coyote time lets a jump land just after walking off a ledge" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    f.wire();

    const hero = try f.character(.init(0, 0));

    // A short platform the character can walk off the end of.
    const ledge = try f.world.create();
    try f.tree.addRoot(&f.world, ledge);
    _ = try f.world.add(ledge, Transform2D{ .position = .init(0, 200) });
    _ = try f.world.add(ledge, physics.RigidBody2D{ .body_type = .static });
    _ = try f.world.add(ledge, physics.CollisionShape2D{ .size = .init(200, 40) });

    f.frames(90);
    try testing.expect(f.world.get(CharacterBody2D, hero).?.on_floor);

    // Walk off the edge.
    f.keys.down = &.{"Right"};
    while (f.world.get(CharacterBody2D, hero).?.on_floor) f.frame();

    // Airborne, but within the window, so the jump still counts. Without
    // coyote time this press would be silently dropped.
    const character = f.world.get(CharacterBody2D, hero).?;
    try testing.expect(!character.on_floor);
    try testing.expect(character.coyote_left > 0);

    const before = f.world.get(Transform2D, hero).?.position.y;
    f.keys.down = &.{ "Right", "Space" };
    f.frames(10);
    try testing.expect(f.world.get(Transform2D, hero).?.position.y < before);
}

test "the coyote window runs out" {
    var f: Fixture = try .init(testing.allocator);
    defer f.deinit();
    f.wire();

    const hero = try f.character(.init(0, 0));

    // No floor at all: the character has never been grounded, so there is no
    // window to be inside and a jump must do nothing.
    f.frames(30);
    const character = f.world.get(CharacterBody2D, hero).?;
    try testing.expectEqual(@as(f32, 0), character.coyote_left);

    const falling = f.world.get(Transform2D, hero).?.position.y;
    f.keys.down = &.{"Space"};
    f.frames(5);
    try testing.expect(f.world.get(Transform2D, hero).?.position.y > falling);
}
