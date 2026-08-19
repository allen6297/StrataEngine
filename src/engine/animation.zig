//! Animation: sprite frames and property tweens.
//!
//! Two things that look unrelated and are the same shape — something changes
//! over time and stops or repeats. They share a step so a scene has one answer
//! to "how far through is it", and so both are driven by the same clock.
//!
//! Driven by frame time rather than the physics tick. A tween is a picture,
//! not a simulation: running it at the fixed rate would make it stutter
//! whenever the display rate and the tick rate disagree, which is most of the
//! time. Physics needs determinism and animation needs smoothness, and those
//! pull in opposite directions.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("ecs.zig");
const math = @import("math.zig");
const render = @import("render.zig");
const scene = @import("scene.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Transform2D = scene.Transform2D;

/// How a tween's value moves between its ends.
///
/// A small fixed set rather than arbitrary curves: these four cover almost
/// everything, and a curve editor is a feature of its own.
pub const Easing = enum {
    linear,
    /// Slow to start. Things entering.
    ease_in,
    /// Slow to stop. Things arriving.
    ease_out,
    /// Slow at both ends. Things moving between two resting places.
    ease_in_out,

    pub fn apply(self: Easing, t: f32) f32 {
        const x = std.math.clamp(t, 0, 1);
        return switch (self) {
            .linear => x,
            .ease_in => x * x,
            .ease_out => 1 - (1 - x) * (1 - x),
            .ease_in_out => if (x < 0.5)
                2 * x * x
            else
                1 - 2 * (1 - x) * (1 - x),
        };
    }
};

/// What a tween moves.
///
/// A fixed set of targets rather than a field path resolved through the
/// registry. The registry could drive any field by name, and that is the right
/// answer for a full animation system with keyframes; this is the small
/// version, and naming the two things scenes actually tween keeps it
/// type-checked and allocation-free.
pub const Target = enum {
    position,
    rotation,
    scale,
    /// A sprite or rect's alpha, so things can fade.
    opacity,
};

/// Moves one property of its own node from `from` to `to` over `duration`.
pub const Tween2D = struct {
    pub const component_name = "tween2d";
    /// Progress is recomputed every frame; writing it to a scene file would
    /// record whatever the last play happened to reach.
    pub const skip_fields = .{"elapsed"};

    target: Target = .position,
    from: Vec2 = .{},
    to: Vec2 = .{},
    /// Seconds. Zero or less snaps straight to `to`, which is what a tween
    /// with no time can honestly mean.
    duration: f32 = 1,
    easing: Easing = .ease_in_out,
    /// Runs forward, then backward, then forward. `looping` decides whether
    /// that repeats.
    ping_pong: bool = false,
    looping: bool = true,
    playing: bool = true,

    elapsed: f32 = 0,

    /// Where the tween is, in 0..1, with easing and ping-pong applied.
    pub fn progress(self: Tween2D) f32 {
        if (self.duration <= 0) return 1;

        var t = self.elapsed / self.duration;
        if (self.ping_pong) {
            // Two passes make a cycle, and the second runs backwards.
            const cycle = @mod(t, 2);
            t = if (cycle > 1) 2 - cycle else cycle;
        } else if (self.looping) {
            t = @mod(t, 1);
        }
        return self.easing.apply(t);
    }

    /// Whether a non-looping tween has run out.
    pub fn finished(self: Tween2D) bool {
        if (self.looping or self.duration <= 0) return false;
        return self.elapsed >= self.duration * (if (self.ping_pong) @as(f32, 2) else 1);
    }

    pub fn value(self: Tween2D) Vec2 {
        const t = self.progress();
        return .init(
            self.from.x + (self.to.x - self.from.x) * t,
            self.from.y + (self.to.y - self.from.y) * t,
        );
    }
};

/// Advances every animation by `dt` seconds.
pub fn step(world: *World, dt: f32) void {
    stepSprites(world, dt);
    stepTweens(world, dt);
}

fn stepSprites(world: *World, dt: f32) void {
    const pool = world.pool(render.AnimatedSprite2D) orelse return;

    for (pool.values()) |*sprite| {
        if (!sprite.playing or sprite.fps <= 0) continue;

        const count = sprite.frameCount();
        if (count <= 1) {
            sprite.frame = 0;
            continue;
        }

        sprite.elapsed += dt;
        const per_frame = 1 / sprite.fps;

        // A while rather than an if: a frame that took longer than several
        // animation frames should skip them, not play them all in slow motion
        // over the following frames.
        while (sprite.elapsed >= per_frame) {
            sprite.elapsed -= per_frame;

            if (sprite.frame + 1 < count) {
                sprite.frame += 1;
            } else if (sprite.looping) {
                sprite.frame = 0;
            } else {
                // Rests on the last frame rather than vanishing or snapping
                // back, which is what a one-shot animation should leave behind.
                sprite.playing = false;
                sprite.elapsed = 0;
                break;
            }
        }
    }
}

fn stepTweens(world: *World, dt: f32) void {
    const pool = world.pool(Tween2D) orelse return;

    for (pool.entities(), 0..) |e, i| {
        const tween = &pool.values()[i];
        if (!tween.playing) continue;

        tween.elapsed += dt;
        if (tween.finished()) {
            // Clamped so the final value is exactly `to` rather than slightly
            // past it, which for a fade means fully invisible rather than
            // nearly.
            tween.elapsed = tween.duration * (if (tween.ping_pong) @as(f32, 2) else 1);
            tween.playing = false;
        }

        apply(world, e, tween.*);
    }
}

fn apply(world: *World, e: Entity, tween: Tween2D) void {
    const v = tween.value();

    switch (tween.target) {
        .position => {
            const transform = world.get(Transform2D, e) orelse return;
            transform.position = v;
        },
        .rotation => {
            const transform = world.get(Transform2D, e) orelse return;
            // Only x is meaningful for a scalar target; y is ignored rather
            // than made an error, because a Vec2 is what the component holds.
            transform.rotation = v.x;
        },
        .scale => {
            const transform = world.get(Transform2D, e) orelse return;
            transform.scale = v;
        },
        .opacity => {
            if (world.get(render.Sprite2D, e)) |sprite| sprite.color.a = v.x;
            if (world.get(render.AnimatedSprite2D, e)) |sprite| sprite.color.a = v.x;
            if (world.get(render.ColorRect, e)) |rect| rect.color.a = v.x;
        },
    }
}

const testing = std.testing;

const Fixture = struct {
    gpa: Allocator,
    world: World,
    tree: scene.Hierarchy,

    fn init(gpa: Allocator) Fixture {
        return .{ .gpa = gpa, .world = .init(gpa), .tree = .empty };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn node(self: *Fixture) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform2D{});
        return e;
    }

    fn run(self: *Fixture, seconds: f32) void {
        var t: f32 = 0;
        while (t < seconds) : (t += 1.0 / 60.0) step(&self.world, 1.0 / 60.0);
    }
};

test "a sprite sheet's cells map to UV rects" {
    const sprite: render.AnimatedSprite2D = .{ .columns = 4, .rows = 2 };

    // Cell zero is the top-left quarter-by-half of the sheet.
    var first = sprite;
    first.frame = 0;
    const a = first.uv();
    try testing.expectApproxEqAbs(@as(f32, 0), a.min.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), a.max.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), a.max.y, 1e-6);

    // Cell five wraps onto the second row.
    var sixth = sprite;
    sixth.frame = 5;
    const b = sixth.uv();
    try testing.expectApproxEqAbs(@as(f32, 0.25), b.min.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b.min.y, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), b.max.y, 1e-6);
}

test "a cell's pixel size is the sheet divided by the grid" {
    const sprite: render.AnimatedSprite2D = .{ .columns = 8, .rows = 4 };
    const cell = sprite.cellSize(.init(256, 128));
    try testing.expectEqual(@as(f32, 32), cell.x);
    try testing.expectEqual(@as(f32, 32), cell.y);
}

test "a frame range shorter than the sheet is respected" {
    var sprite: render.AnimatedSprite2D = .{ .columns = 4, .rows = 1, .first = 1, .last = 3 };
    try testing.expectEqual(@as(u16, 2), sprite.frameCount());

    // Frame zero of the animation is cell one of the sheet.
    sprite.frame = 0;
    try testing.expectApproxEqAbs(@as(f32, 0.25), sprite.uv().min.x, 1e-6);
    sprite.frame = 1;
    try testing.expectApproxEqAbs(@as(f32, 0.5), sprite.uv().min.x, 1e-6);
}

test "a sprite advances at its frame rate and loops" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.AnimatedSprite2D{ .columns = 4, .rows = 1, .fps = 10 });

    // A tenth of a second is one frame.
    f.run(0.11);
    try testing.expectEqual(@as(u16, 1), f.world.get(render.AnimatedSprite2D, e).?.frame);

    // Four frames at 10fps is 0.4s, so just past that is back to the start.
    f.run(0.3);
    try testing.expectEqual(@as(u16, 0), f.world.get(render.AnimatedSprite2D, e).?.frame);
    try testing.expect(f.world.get(render.AnimatedSprite2D, e).?.playing);
}

test "a one-shot sprite stops on its last frame" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.AnimatedSprite2D{
        .columns = 4,
        .rows = 1,
        .fps = 10,
        .looping = false,
    });

    f.run(2);
    const sprite = f.world.get(render.AnimatedSprite2D, e).?;
    // Resting on the last frame, not the first and not gone: an explosion
    // that snapped back to its first frame would read as a loop.
    try testing.expectEqual(@as(u16, 3), sprite.frame);
    try testing.expect(!sprite.playing);
}

test "a long frame skips ahead rather than playing in slow motion" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.AnimatedSprite2D{ .columns = 8, .rows = 1, .fps = 10 });

    // Half a second in one step is five frames' worth. Consuming one per call
    // would leave the animation running behind wall clock forever after any
    // hitch.
    step(&f.world, 0.5);
    try testing.expectEqual(@as(u16, 5), f.world.get(render.AnimatedSprite2D, e).?.frame);
}

test "a single-frame sprite is left alone" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.AnimatedSprite2D{ .columns = 1, .rows = 1, .fps = 60 });

    f.run(1);
    try testing.expectEqual(@as(u16, 0), f.world.get(render.AnimatedSprite2D, e).?.frame);
}

test "easing keeps its ends and bends the middle" {
    for ([_]Easing{ .linear, .ease_in, .ease_out, .ease_in_out }) |easing| {
        try testing.expectApproxEqAbs(@as(f32, 0), easing.apply(0), 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 1), easing.apply(1), 1e-6);
        // Out of range is clamped, so a tween that overshoots its time does
        // not overshoot its value.
        try testing.expectApproxEqAbs(@as(f32, 0), easing.apply(-3), 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 1), easing.apply(9), 1e-6);
    }

    // Ease-in starts slower than linear and ease-out starts faster; if they
    // were swapped everything would still animate and feel wrong.
    try testing.expect(Easing.ease_in.apply(0.25) < 0.25);
    try testing.expect(Easing.ease_out.apply(0.25) > 0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.5), Easing.ease_in_out.apply(0.5), 1e-5);
}

test "a tween moves its node and stops at the end" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, Tween2D{
        .target = .position,
        .from = .init(0, 0),
        .to = .init(100, 0),
        .duration = 1,
        .easing = .linear,
        .looping = false,
    });

    f.run(0.5);
    const midway = f.world.get(Transform2D, e).?.position.x;
    try testing.expect(midway > 30 and midway < 70);

    f.run(1);
    // Exactly the destination, not near it: a fade that stops at 0.98 alpha
    // leaves something faintly visible.
    try testing.expectApproxEqAbs(@as(f32, 100), f.world.get(Transform2D, e).?.position.x, 1e-4);
    try testing.expect(!f.world.get(Tween2D, e).?.playing);
}

test "a looping tween returns to its start" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, Tween2D{
        .target = .position,
        .from = .init(0, 0),
        .to = .init(100, 0),
        .duration = 1,
        .easing = .linear,
    });

    f.run(1.02);
    // Just past a full cycle, so back near the beginning rather than parked
    // at the end.
    try testing.expect(f.world.get(Transform2D, e).?.position.x < 10);
    try testing.expect(f.world.get(Tween2D, e).?.playing);
}

test "ping-pong comes back instead of jumping back" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, Tween2D{
        .target = .position,
        .from = .init(0, 0),
        .to = .init(100, 0),
        .duration = 1,
        .easing = .linear,
        .ping_pong = true,
    });

    f.run(1.0);
    try testing.expectApproxEqAbs(@as(f32, 100), f.world.get(Transform2D, e).?.position.x, 5);

    // Halfway through the return leg.
    f.run(0.5);
    const back = f.world.get(Transform2D, e).?.position.x;
    try testing.expect(back > 30 and back < 70);
}

test "a tween can fade a sprite" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.Sprite2D{ .color = .{ .r = 1, .g = 1, .b = 1, .a = 1 } });
    _ = try f.world.add(e, Tween2D{
        .target = .opacity,
        .from = .init(1, 0),
        .to = .init(0, 0),
        .duration = 1,
        .easing = .linear,
        .looping = false,
    });

    f.run(1.5);
    try testing.expectApproxEqAbs(@as(f32, 0), f.world.get(render.Sprite2D, e).?.color.a, 1e-4);
}

test "a zero-length tween lands on its destination" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, Tween2D{
        .target = .position,
        .from = .init(0, 0),
        .to = .init(42, 7),
        .duration = 0,
        .looping = false,
    });

    // A duration of zero is a legitimate thing to type, and dividing by it
    // would give NaN and move the node nowhere findable.
    step(&f.world, 1.0 / 60.0);
    const p = f.world.get(Transform2D, e).?.position;
    try testing.expectEqual(@as(f32, 42), p.x);
    try testing.expectEqual(@as(f32, 7), p.y);
}

test "a paused animation does not move" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.node();
    _ = try f.world.add(e, render.AnimatedSprite2D{ .columns = 4, .rows = 1, .playing = false });
    _ = try f.world.add(e, Tween2D{
        .target = .position,
        .to = .init(100, 0),
        .playing = false,
    });

    f.run(2);
    try testing.expectEqual(@as(u16, 0), f.world.get(render.AnimatedSprite2D, e).?.frame);
    try testing.expectEqual(@as(f32, 0), f.world.get(Transform2D, e).?.position.x);
}
