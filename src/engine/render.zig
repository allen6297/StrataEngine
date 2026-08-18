//! 2D rendering: what to draw and where it lands on screen.
//!
//! This builds a **draw list** — a flat array of screen-space quads — and
//! stops there. Rasterising it is a backend's job. The editor's viewport
//! submits the list through dvui; the runtime will eventually submit it
//! through SDL_GPU directly.
//!
//! Splitting it that way keeps the part worth testing on this side of the
//! line. Camera maths, the world-to-screen chain, and culling are all plain
//! functions over plain data, and none of them need a GPU to check.
//!
//! `ColorRect` is a solid rectangle rather than a textured sprite because
//! nothing can reference a texture yet: `AssetId` has no import pipeline
//! behind it. `Sprite2D` arrives with that, and slots into the same list.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The engine's own SDL_GPU pass. The editor viewport submits the same draw
/// list through dvui instead; this is what `strata_runtime` uses.
pub const gpu = @import("render/gpu.zig");

const assets = @import("assets.zig");
const ecs = @import("ecs.zig");
const math = @import("math.zig");
const scene = @import("scene.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Color = math.Color;
const AssetId = assets.AssetId;
const Transform2D = scene.Transform2D;

/// A solid rectangle, centred on its node's origin.
///
/// Centred rather than corner-anchored so that rotating and scaling a node
/// behave the way the transform gizmo will imply.
pub const ColorRect = struct {
    size: Vec2 = .{ .x = 64, .y = 64 },
    color: Color = .{ .r = 0.35, .g = 0.55, .b = 0.9, .a = 1 },
};

/// A textured sprite. `size` of zero means "use the texture's own size", so a
/// sprite dropped into a scene appears at its natural dimensions without
/// anyone typing them in.
pub const Sprite2D = struct {
    texture: AssetId = .none,
    size: Vec2 = .{},
    /// Multiplied with the texture. White leaves it alone.
    color: Color = .{},
};

/// Screen-space quad, corners in order: top-left, top-right, bottom-right,
/// bottom-left of the *untransformed* rectangle. Rotation can put them
/// anywhere, so nothing downstream may assume they are axis-aligned.
pub const Quad = struct {
    corners: [4]Vec2,
    /// Which node drew this. Carried so the editor can hit-test the picture
    /// rather than re-deriving screen bounds from the world, which would mean
    /// two implementations of the same projection that can disagree.
    entity: Entity = .none,
    color: Color,
    /// `.none` draws a solid colour. A backend resolves this to its own
    /// texture object; the draw list stays free of GPU handles so both
    /// backends can consume it.
    texture: AssetId = .none,

    /// Axis-aligned bounds, for culling and hit-testing.
    pub fn bounds(q: Quad) Bounds {
        var b: Bounds = .{
            .min = q.corners[0],
            .max = q.corners[0],
        };
        for (q.corners[1..]) |c| {
            b.min.x = @min(b.min.x, c.x);
            b.min.y = @min(b.min.y, c.y);
            b.max.x = @max(b.max.x, c.x);
            b.max.y = @max(b.max.y, c.y);
        }
        return b;
    }
};

pub const Bounds = struct {
    min: Vec2,
    max: Vec2,

    pub fn overlaps(a: Bounds, b: Bounds) bool {
        return a.min.x <= b.max.x and a.max.x >= b.min.x and
            a.min.y <= b.max.y and a.max.y >= b.min.y;
    }
};

/// Where the viewport is looking.
///
/// `center` is the world point at the middle of the viewport, and `zoom` is
/// screen pixels per world unit. Y runs downward on screen, matching both the
/// window and the 2D convention where +Y is down.
pub const Camera2D = struct {
    center: Vec2 = .{},
    zoom: f32 = 1,

    pub fn worldToScreen(cam: Camera2D, world: Vec2, viewport: Vec2) Vec2 {
        return .{
            .x = (world.x - cam.center.x) * cam.zoom + viewport.x * 0.5,
            .y = (world.y - cam.center.y) * cam.zoom + viewport.y * 0.5,
        };
    }

    pub fn screenToWorld(cam: Camera2D, screen: Vec2, viewport: Vec2) Vec2 {
        if (cam.zoom == 0) return cam.center;
        return .{
            .x = (screen.x - viewport.x * 0.5) / cam.zoom + cam.center.x,
            .y = (screen.y - viewport.y * 0.5) / cam.zoom + cam.center.y,
        };
    }

    /// Moves the camera so the world point under `screen` stays put while the
    /// zoom changes. Without this, zooming drifts away from the cursor.
    pub fn zoomAround(cam: *Camera2D, screen: Vec2, viewport: Vec2, factor: f32) void {
        const anchor = cam.screenToWorld(screen, viewport);
        cam.zoom = std.math.clamp(cam.zoom * factor, min_zoom, max_zoom);
        const after = cam.screenToWorld(screen, viewport);
        cam.center = cam.center.add(anchor.sub(after));
    }

    pub const min_zoom = 0.02;
    pub const max_zoom = 64;
};

/// A camera that lives in the scene.
///
/// Separate from `Camera2D`, which is the maths. This is the component that
/// says "the view follows this node", and `activeCamera` turns it plus the
/// node's world transform into a `Camera2D`. Keeping the two apart means the
/// editor can look wherever it likes without a camera node existing, and a
/// game can move its camera by moving a node — including parenting it to the
/// player, which is the usual way to make one follow.
pub const Camera2DNode = struct {
    pub const component_name = "camera2d";

    /// Only one camera can be looking at a time. When several are marked
    /// current the first in the pool wins, which is arbitrary but stable.
    current: bool = true,
    zoom: f32 = 1,
    /// Shifts the view without moving the node, for a camera that should lead
    /// the player rather than centre on them.
    offset: Vec2 = .{},
};

/// The camera the scene says to look through, or null when it has none.
///
/// Reads the node's world transform, so a camera parented to a moving node
/// follows it with no code in between.
pub fn activeCamera(world: *const World) ?Camera2D {
    const pool = world.pool(Camera2DNode) orelse return null;

    for (pool.entities(), pool.values()) |e, cam| {
        if (!cam.current) continue;
        const transform = world.get(scene.Transform2D, e) orelse continue;
        return .{
            .center = transform.world.origin.add(cam.offset),
            .zoom = cam.zoom,
        };
    }
    return null;
}

/// Answers "how big is this texture", so a sprite that did not specify a size
/// can use the image's own. Supplied by whoever owns the loaded textures.
/// Whether a convex quad contains a point.
///
/// Sign of the cross product against each edge: inside means the point is on
/// the same side of all four. Works for a rotated or scaled quad, which an
/// axis-aligned bounds test would not.
fn containsPoint(corners: [4]Vec2, point: Vec2) bool {
    var positive = false;
    var negative = false;
    for (corners, 0..) |a, i| {
        const b = corners[(i + 1) % 4];
        const cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x);
        if (cross > 0) positive = true;
        if (cross < 0) negative = true;
        // A point exactly on an edge counts as inside, so clicking a border
        // is not a miss.
        if (positive and negative) return false;
    }
    return true;
}

pub const TextureSizes = struct {
    ctx: ?*anyopaque = null,
    lookup: *const fn (ctx: ?*anyopaque, id: AssetId) ?Vec2,

    /// Nothing is known, so sprites without an explicit size are skipped
    /// rather than drawn at a guessed one.
    pub const none: TextureSizes = .{ .lookup = lookupNothing };

    fn lookupNothing(ctx: ?*anyopaque, id: AssetId) ?Vec2 {
        _ = ctx;
        _ = id;
        return null;
    }
};

pub const DrawList = struct {
    quads: std.ArrayList(Quad) = .empty,
    /// Quads skipped because they fell outside the viewport.
    culled: usize = 0,

    pub const empty: DrawList = .{};

    /// The node drawn nearest the front at `point`, in the same screen space
    /// the quads are in.
    ///
    /// Back to front, because later quads are drawn over earlier ones and a
    /// click should hit what the eye sees.
    pub fn pick(self: *const DrawList, point: Vec2) Entity {
        var i = self.quads.items.len;
        while (i > 0) {
            i -= 1;
            if (containsPoint(self.quads.items[i].corners, point)) {
                return self.quads.items[i].entity;
            }
        }
        return .none;
    }

    pub fn deinit(self: *DrawList, gpa: Allocator) void {
        self.quads.deinit(gpa);
        self.* = undefined;
    }

    /// Rebuilds the list from every entity carrying a `ColorRect` and a
    /// `Transform2D`.
    ///
    /// Reads `Transform2D.world`, so propagation must have run this frame —
    /// otherwise it draws where things were, not where they are.
    pub fn build(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        camera: Camera2D,
        viewport: Vec2,
    ) Allocator.Error!void {
        return self.buildWith(gpa, world, camera, viewport, TextureSizes.none);
    }

    /// As `build`, but with a way to ask how big a texture is — which is what
    /// lets a sprite with no explicit size draw at its natural dimensions.
    pub fn buildWith(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        camera: Camera2D,
        viewport: Vec2,
        sizes: TextureSizes,
    ) Allocator.Error!void {
        self.quads.clearRetainingCapacity();
        self.culled = 0;

        const screen: Bounds = .{ .min = .{}, .max = viewport };

        if (world.pool(ColorRect)) |pool| {
            for (pool.entities(), pool.values()) |e, rect| {
                try self.emit(gpa, world, e, camera, viewport, screen, rect.size, rect.color, .none);
            }
        }

        if (world.pool(Sprite2D)) |pool| {
            for (pool.entities(), pool.values()) |e, sprite| {
                const size = if (sprite.size.x > 0 and sprite.size.y > 0)
                    sprite.size
                else
                    sizes.lookup(sizes.ctx, sprite.texture) orelse continue;

                try self.emit(gpa, world, e, camera, viewport, screen, size, sprite.color, sprite.texture);
            }
        }
    }

    fn emit(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        e: Entity,
        camera: Camera2D,
        viewport: Vec2,
        screen: Bounds,
        size: Vec2,
        color: Color,
        texture: AssetId,
    ) Allocator.Error!void {
        const transform = world.get(Transform2D, e) orelse return;

        const half = size.scaled(0.5);
        const local = [4]Vec2{
            .{ .x = -half.x, .y = -half.y },
            .{ .x = half.x, .y = -half.y },
            .{ .x = half.x, .y = half.y },
            .{ .x = -half.x, .y = half.y },
        };

        var quad: Quad = .{ .corners = undefined, .color = color, .texture = texture, .entity = e };
        for (local, 0..) |corner, i| {
            quad.corners[i] = camera.worldToScreen(transform.world.xform(corner), viewport);
        }

        if (!quad.bounds().overlaps(screen)) {
            self.culled += 1;
            return;
        }
        try self.quads.append(gpa, quad);
    }
};

const testing = std.testing;
const Hierarchy = scene.Hierarchy;
const eps = 1e-4;

test {
    // Without this the GPU backend is never referenced, so Zig never analyses
    // it and its tests silently do not run.
    testing.refAllDecls(@This());
}

test "the camera centres the world origin by default" {
    const cam: Camera2D = .{};
    const viewport: Vec2 = .{ .x = 800, .y = 600 };

    try testing.expect(cam.worldToScreen(.{}, viewport).approxEql(.init(400, 300), eps));
    try testing.expect(cam.worldToScreen(.init(100, 50), viewport).approxEql(.init(500, 350), eps));
}

test "screenToWorld inverts worldToScreen" {
    const cam: Camera2D = .{ .center = .init(120, -40), .zoom = 2.5 };
    const viewport: Vec2 = .{ .x = 640, .y = 480 };

    for ([_]Vec2{ .{}, .init(1, 1), .init(-300, 220), .init(5000, -5000) }) |world| {
        const round_tripped = cam.screenToWorld(cam.worldToScreen(world, viewport), viewport);
        try testing.expect(round_tripped.approxEql(world, 1e-2));
    }
}

test "zooming keeps the point under the cursor still" {
    var cam: Camera2D = .{ .center = .init(10, 10), .zoom = 1 };
    const viewport: Vec2 = .{ .x = 800, .y = 600 };
    const cursor: Vec2 = .init(650, 120);

    const before = cam.screenToWorld(cursor, viewport);
    cam.zoomAround(cursor, viewport, 2.0);
    const after = cam.screenToWorld(cursor, viewport);

    try testing.expect(after.approxEql(before, 1e-2));
    try testing.expectEqual(@as(f32, 2), cam.zoom);
}

test "zoom stays within its limits" {
    var cam: Camera2D = .{};
    const viewport: Vec2 = .{ .x = 800, .y = 600 };

    for (0..40) |_| cam.zoomAround(.init(400, 300), viewport, 2.0);
    try testing.expectEqual(Camera2D.max_zoom, cam.zoom);

    for (0..80) |_| cam.zoomAround(.init(400, 300), viewport, 0.5);
    try testing.expectEqual(Camera2D.min_zoom, cam.zoom);
}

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

    fn rect(self: *Fixture, parent: Entity, pos: Vec2, size: Vec2) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        _ = try self.world.add(e, Transform2D{ .position = pos });
        _ = try self.world.add(e, ColorRect{ .size = size });
        return e;
    }

    fn propagate(self: *Fixture) !void {
        try scene.propagateAll(&self.tree, &self.world, self.gpa);
    }
};

test "a rect is centred on its node and sized in world units" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.rect(.none, .init(0, 0), .init(100, 60));
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);

    const viewport: Vec2 = .{ .x = 800, .y = 600 };
    try list.build(testing.allocator, &f.world, .{}, viewport);

    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
    const b = list.quads.items[0].bounds();
    try testing.expect(b.min.approxEql(.init(350, 270), eps));
    try testing.expect(b.max.approxEql(.init(450, 330), eps));
}

test "a child rect inherits its parent's transform" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.rect(.none, .init(100, 0), .init(10, 10));
    // Scaling the parent scales the child's rect too, not just its position.
    f.world.get(Transform2D, parent).?.scale = .init(2, 2);
    _ = try f.rect(parent, .init(50, 0), .init(20, 20));
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);

    const viewport: Vec2 = .{ .x = 800, .y = 600 };
    try list.build(testing.allocator, &f.world, .{}, viewport);
    try testing.expectEqual(@as(usize, 2), list.quads.items.len);

    // The child sits at 100 + 50*2 = 200 in world space and is 40 wide.
    for (list.quads.items) |quad| {
        const b = quad.bounds();
        if (b.max.x - b.min.x < 30) continue; // the parent's 20-wide quad
        try testing.expect(b.min.approxEql(.init(400 + 180, 300 - 20), eps));
        try testing.expect(b.max.approxEql(.init(400 + 220, 300 + 20), eps));
    }
}

test "rotation produces a quad that is no longer axis-aligned" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.rect(.none, .{}, .init(100, 100));
    f.world.get(Transform2D, e).?.rotation = std.math.pi / 4.0;
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, .{}, .{ .x = 800, .y = 600 });

    const quad = list.quads.items[0];
    // A square turned 45 degrees has corners on the axes through its centre.
    try testing.expect(@abs(quad.corners[0].x - 400) < 1);
    const b = quad.bounds();
    try testing.expect(b.max.x - b.min.x > 130); // sqrt(2) * 100
}

test "offscreen rects are culled" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.rect(.none, .init(0, 0), .init(10, 10)); // centre, visible
    _ = try f.rect(.none, .init(100000, 0), .init(10, 10)); // far right
    _ = try f.rect(.none, .init(0, -100000), .init(10, 10)); // far above
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, .{}, .{ .x = 800, .y = 600 });

    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
    try testing.expectEqual(@as(usize, 2), list.culled);
}

test "a rect straddling the edge is kept" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Centre 410 left of the viewport middle, so it hangs off the left edge
    // while still overlapping.
    _ = try f.rect(.none, .init(-410, 0), .init(100, 100));
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, .{}, .{ .x = 800, .y = 600 });

    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
    try testing.expectEqual(@as(usize, 0), list.culled);
}

test "a node without a transform contributes nothing" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const loose = try f.world.create();
    _ = try f.world.add(loose, ColorRect{});
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, .{}, .{ .x = 800, .y = 600 });

    try testing.expectEqual(@as(usize, 0), list.quads.items.len);
}

test "rebuilding does not accumulate" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.rect(.none, .{}, .init(10, 10));
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(testing.allocator);

    const viewport: Vec2 = .{ .x = 800, .y = 600 };
    for (0..5) |_| try list.build(testing.allocator, &f.world, .{}, viewport);
    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
}

test "picking finds the node under a point" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa);
    defer fixture.deinit();

    const left = try fixture.rect(.none, .init(-100, 0), .init(50, 50));
    const right = try fixture.rect(.none, .init(100, 0), .init(50, 50));
    try fixture.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    const viewport: Vec2 = .init(800, 600);
    try list.build(gpa, &fixture.world, .{}, viewport);

    // Screen centre is world origin, so the two sit either side of it.
    try testing.expectEqual(left, list.pick(.init(300, 300)));
    try testing.expectEqual(right, list.pick(.init(500, 300)));
    // Empty space is nothing, not the nearest thing.
    try testing.expectEqual(Entity.none, list.pick(.init(400, 300)));
    try testing.expectEqual(Entity.none, list.pick(.init(10, 10)));
}

test "picking returns the node in front" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa);
    defer fixture.deinit();

    // Same place, so only draw order can decide. Later wins, because that is
    // what is visible.
    _ = try fixture.rect(.none, .init(0, 0), .init(100, 100));
    const front = try fixture.rect(.none, .init(0, 0), .init(100, 100));
    try fixture.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.build(gpa, &fixture.world, .{}, .init(800, 600));

    try testing.expectEqual(front, list.pick(.init(400, 300)));
}

test "picking respects rotation" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa);
    defer fixture.deinit();

    const e = try fixture.rect(.none, .init(0, 0), .init(200, 40));
    fixture.world.get(Transform2D, e).?.rotation = std.math.pi / 2.0;
    try fixture.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.build(gpa, &fixture.world, .{}, .init(800, 600));

    // Turned a quarter turn, so it is now tall and thin: a point above the
    // centre hits, one to the side does not. An axis-aligned bounds test
    // would get both wrong.
    try testing.expectEqual(e, list.pick(.init(400, 380)));
    try testing.expectEqual(Entity.none, list.pick(.init(480, 300)));
}
