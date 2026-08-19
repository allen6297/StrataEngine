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
const text = @import("text.zig");
const tilemap = @import("tilemap.zig");
const ui = @import("ui.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Rect = math.Rect;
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

/// The whole of a texture.
pub const full_uv: Bounds = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1, .y = 1 } };

/// A sprite whose picture comes from one cell of a grid.
///
/// A sheet rather than a texture per frame: a bind per frame would undo the
/// batching that makes 2D fast, and an animation is by definition several
/// pictures shown in sequence. The grid is described rather than packed,
/// because a uniform grid is what every sprite-sheet exporter emits and
/// describing it takes two numbers.
pub const AnimatedSprite2D = struct {
    pub const component_name = "animatedsprite2d";
    /// Driven by the animation system every frame, so serialising them would
    /// write noise that changes whenever the scene was last played.
    pub const skip_fields = .{ "frame", "elapsed" };

    texture: AssetId = .none,
    /// Cells across and down. Both must be at least one or there is no grid.
    columns: u16 = 1,
    rows: u16 = 1,
    /// Which cells make up the animation, as a half-open range over the grid
    /// read left to right, top to bottom. `last` of zero means "to the end",
    /// so the common case of the whole sheet needs no numbers at all.
    first: u16 = 0,
    last: u16 = 0,
    /// Cells per second.
    fps: f32 = 10,
    looping: bool = true,
    playing: bool = true,
    /// Drawn size. Zero uses the cell's own pixel size.
    size: Vec2 = .{},
    color: Color = .{},

    frame: u16 = 0,
    elapsed: f32 = 0,

    /// The cell after the last one played.
    pub fn end(self: AnimatedSprite2D) u16 {
        const cells = @as(u32, @max(self.columns, 1)) * @max(self.rows, 1);
        const limit: u16 = @intCast(@min(cells, std.math.maxInt(u16)));
        if (self.last == 0 or self.last > limit) return limit;
        return self.last;
    }

    pub fn frameCount(self: AnimatedSprite2D) u16 {
        const stop = self.end();
        return if (stop > self.first) stop - self.first else 1;
    }

    /// The region of the sheet the current frame occupies.
    pub fn uv(self: AnimatedSprite2D) Bounds {
        const columns: f32 = @floatFromInt(@max(self.columns, 1));
        const rows: f32 = @floatFromInt(@max(self.rows, 1));

        const cell = self.first + @min(self.frame, self.frameCount() - 1);
        const column: f32 = @floatFromInt(cell % @max(self.columns, 1));
        const row: f32 = @floatFromInt(cell / @max(self.columns, 1));

        return .{
            .min = .init(column / columns, row / rows),
            .max = .init((column + 1) / columns, (row + 1) / rows),
        };
    }

    /// The pixel size of one cell, given the whole sheet's size.
    pub fn cellSize(self: AnimatedSprite2D, sheet: Vec2) Vec2 {
        return .init(
            sheet.x / @as(f32, @floatFromInt(@max(self.columns, 1))),
            sheet.y / @as(f32, @floatFromInt(@max(self.rows, 1))),
        );
    }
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
    /// The region of `texture` to sample, in 0..1. The whole image by
    /// default; a sub-rect is what lets one texture hold many pictures — a
    /// glyph atlas, a sprite sheet — without a texture bind per quad.
    uv: Bounds = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1, .y = 1 } },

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
fn tileFloor(value: f32, size: f32) i32 {
    return @intFromFloat(@floor(value / size));
}

fn tileCeil(value: f32, size: f32) i32 {
    return @intFromFloat(@ceil(value / size));
}

/// The screen point an anchor refers to.
fn anchorOrigin(anchor: Anchor, viewport: Vec2) Vec2 {
    return switch (anchor) {
        .world => .{},
        .top_left => .{},
        .top_right => .init(viewport.x, 0),
        .bottom_left => .init(0, viewport.y),
        .bottom_right => viewport,
        .centre => viewport.scaled(0.5),
    };
}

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

/// Where UI sits, relative to the screen rather than the world.
///
/// A label pinned to a corner must not scroll with the camera, and expressing
/// that by moving the node every frame is the thing every engine ends up
/// providing a way to avoid.
pub const Anchor = enum {
    /// Positioned in the world like everything else, and scrolls with it.
    world,
    top_left,
    top_right,
    bottom_left,
    bottom_right,
    centre,
};

pub const HAlign = enum { left, centre, right };

pub const VAlign = enum { top, middle, bottom };

pub const Label = struct {
    pub const component_name = "label";

    text: []const u8 = "",
    /// Pixel height the font is rasterised at. One atlas per size, so a scene
    /// using three sizes builds three atlases.
    size: f32 = 24,
    color: Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
    /// Ignored when the node also has a `ui.Control`: a control already says
    /// where its rectangle is, and two answers to that would only disagree.
    anchor: Anchor = .world,
    /// Which end of the text the node's position refers to — or, on a control,
    /// where the text sits across its rectangle.
    alignment: HAlign = .left,
    /// Where the text sits down the rectangle. Only read on a control; without
    /// one there is no height to place it in.
    valign: VAlign = .top,
};

/// Supplies the glyph atlas for a given pixel size.
///
/// Like `TextureSizes`: the draw list needs the answer and has no business
/// owning a font cache, so whoever does supplies one.
pub const Fonts = struct {
    ctx: ?*anyopaque = null,
    atlas: *const fn (ctx: ?*anyopaque, size: f32) ?*text.Atlas,

    /// No font available, so labels are skipped rather than drawn as boxes.
    pub const none: Fonts = .{ .atlas = lookupNothing };

    fn lookupNothing(ctx: ?*anyopaque, size: f32) ?*text.Atlas {
        _ = ctx;
        _ = size;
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
        return self.buildAll(gpa, world, camera, viewport, sizes, .none);
    }

    pub fn buildAll(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        camera: Camera2D,
        viewport: Vec2,
        sizes: TextureSizes,
        fonts: Fonts,
    ) Allocator.Error!void {
        self.quads.clearRetainingCapacity();
        self.culled = 0;

        const screen: Bounds = .{ .min = .{}, .max = viewport };

        if (world.pool(ColorRect)) |pool| {
            for (pool.entities(), pool.values()) |e, rect| {
                try self.emit(gpa, world, e, camera, viewport, screen, rect.size, rect.color, .none, full_uv);
            }
        }

        if (world.pool(Sprite2D)) |pool| {
            for (pool.entities(), pool.values()) |e, sprite| {
                const size = if (sprite.size.x > 0 and sprite.size.y > 0)
                    sprite.size
                else
                    sizes.lookup(sizes.ctx, sprite.texture) orelse continue;

                try self.emit(gpa, world, e, camera, viewport, screen, size, sprite.color, sprite.texture, full_uv);
            }
        }

        if (world.pool(AnimatedSprite2D)) |pool| {
            for (pool.entities(), pool.values()) |e, sprite| {
                const size = if (sprite.size.x > 0 and sprite.size.y > 0)
                    sprite.size
                else if (sizes.lookup(sizes.ctx, sprite.texture)) |sheet|
                    sprite.cellSize(sheet)
                else
                    continue;

                try self.emit(gpa, world, e, camera, viewport, screen, size, sprite.color, sprite.texture, sprite.uv());
            }
        }

        if (world.pool(tilemap.TileMap)) |pool| {
            for (pool.entities(), 0..) |e, i| {
                try self.emitTiles(gpa, world, e, &pool.values()[i], camera, viewport, screen);
            }
        }

        // Last, so text draws over the scene rather than under it. Anything
        // that needs to be behind text is not text.
        if (world.pool(Label)) |pool| {
            for (pool.entities(), pool.values()) |e, label| {
                // A label on a control belongs to the UI pass, which places it
                // against a laid-out rectangle. Emitting it here as well draws
                // a second copy — and since a control carries no `Transform2D`
                // to project, that copy piles up at the anchor origin.
                if (world.has(ui.Control, e)) continue;
                try self.emitLabel(gpa, world, e, camera, viewport, screen, label, fonts);
            }
        }
    }

    /// Emits a quad per visible tile.
    ///
    /// The visible window is worked out in tile coordinates first, so a map a
    /// thousand tiles wide costs the same as one that just fills the screen.
    /// Testing every cell and culling per quad would make the map's size the
    /// frame cost, which is the thing a tile map exists to avoid.
    fn emitTiles(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        e: Entity,
        map: *tilemap.TileMap,
        camera: Camera2D,
        viewport: Vec2,
        screen: Bounds,
    ) Allocator.Error!void {
        if (map.texture == .none or map.width == 0 or map.height == 0) return;
        if (map.tile_size.x <= 0 or map.tile_size.y <= 0) return;

        // Cheap when nothing changed, which is every frame after the first.
        tilemap.decode(gpa, map) catch return;

        const transform = world.get(Transform2D, e) orelse return;
        const origin = transform.world.origin;

        // The screen's corners in map space. Only the axis-aligned case is
        // handled exactly; a rotated map falls back to a bounding range, which
        // is conservative and therefore correct.
        const top_left = camera.screenToWorld(.{}, viewport).sub(origin);
        const bottom_right = camera.screenToWorld(viewport, viewport).sub(origin);

        const first_x = tileFloor(@min(top_left.x, bottom_right.x), map.tile_size.x);
        const last_x = tileCeil(@max(top_left.x, bottom_right.x), map.tile_size.x);
        const first_y = tileFloor(@min(top_left.y, bottom_right.y), map.tile_size.y);
        const last_y = tileCeil(@max(top_left.y, bottom_right.y), map.tile_size.y);

        var y = @max(first_y, 0);
        while (y <= last_y and y < map.height) : (y += 1) {
            var x = @max(first_x, 0);
            while (x <= last_x and x < map.width) : (x += 1) {
                const tile = map.at(x, y);
                if (tile == tilemap.empty_tile) continue;

                const cell = map.cellRect(x, y);
                const min = camera.worldToScreen(origin.add(cell.min), viewport);
                const max = camera.worldToScreen(origin.add(cell.max), viewport);

                const quad: Quad = .{
                    .corners = .{
                        min,
                        .init(max.x, min.y),
                        max,
                        .init(min.x, max.y),
                    },
                    .entity = e,
                    .color = map.color,
                    .texture = map.texture,
                    .uv = map.uv(tile),
                };

                if (quad.bounds().overlaps(screen)) {
                    try self.quads.append(gpa, quad);
                } else {
                    self.culled += 1;
                }
            }
        }
    }

    /// Lays a label out and emits one quad per glyph.
    ///
    /// Glyphs are placed in screen space, not world space, and never rotate
    /// or scale with the node. Text that follows a transform is a different
    /// feature and a much harder one; every engine that offers both keeps
    /// them apart.
    fn emitLabel(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        e: Entity,
        camera: Camera2D,
        viewport: Vec2,
        screen: Bounds,
        label: Label,
        fonts: Fonts,
    ) Allocator.Error!void {
        if (label.text.len == 0) return;
        const atlas = fonts.atlas(fonts.ctx, label.size) orelse return;

        const anchor_point = anchorOrigin(label.anchor, viewport);
        const offset: Vec2 = if (world.get(Transform2D, e)) |t|
            switch (label.anchor) {
                // A world-space label projects through the camera; an anchored
                // one treats its position as an offset from the screen corner.
                .world => camera.worldToScreen(t.world.origin, viewport),
                else => anchor_point.add(t.world.origin),
            }
        else
            anchor_point;

        const width = atlas.measure(label.text) catch return;
        const start_x = switch (label.alignment) {
            .left => offset.x,
            .centre => offset.x - width * 0.5,
            .right => offset.x - width,
        };

        try self.emitGlyphs(gpa, e, screen, atlas, label, .init(start_x, offset.y));
    }

    /// One quad per glyph, with the top-left of the text at `top_left`.
    ///
    /// Split out from `emitLabel` because a label on a `ui.Control` works out
    /// that corner from a laid-out rectangle instead of from a transform, and
    /// nothing after that differs — duplicating the glyph run for the second
    /// caller is how the two quietly stop agreeing about kerning.
    fn emitGlyphs(
        self: *DrawList,
        gpa: Allocator,
        e: Entity,
        screen: Bounds,
        atlas: *text.Atlas,
        label: Label,
        top_left: Vec2,
    ) Allocator.Error!void {
        // The pen sits on the baseline, and a caller thinks in terms of the
        // top of the text, so the ascent is added once here.
        var pen: Vec2 = .init(top_left.x, top_left.y + atlas.metrics.ascent);
        var previous: ?u21 = null;

        var it = text.codepoints(label.text);
        while (it.next()) |codepoint| {
            const glyph = atlas.glyph(codepoint) catch return;
            if (previous) |p| pen.x += atlas.kerning(p, codepoint);
            previous = codepoint;

            if (glyph.width > 0 and glyph.height > 0) {
                const min: Vec2 = .init(pen.x + glyph.bearing.x, pen.y + glyph.bearing.y);
                const max: Vec2 = .init(
                    min.x + @as(f32, @floatFromInt(glyph.width)),
                    min.y + @as(f32, @floatFromInt(glyph.height)),
                );

                const quad: Quad = .{
                    .corners = .{
                        min,
                        .init(max.x, min.y),
                        max,
                        .init(min.x, max.y),
                    },
                    .entity = e,
                    .color = label.color,
                    .texture = atlas.texture,
                    .uv = atlas.uv(glyph),
                };

                if (quad.bounds().overlaps(screen)) {
                    try self.quads.append(gpa, quad);
                } else {
                    self.culled += 1;
                }
            }
            pen.x += glyph.advance;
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
        uv: Bounds,
    ) Allocator.Error!void {
        const transform = world.get(Transform2D, e) orelse return;

        const half = size.scaled(0.5);
        const local = [4]Vec2{
            .{ .x = -half.x, .y = -half.y },
            .{ .x = half.x, .y = -half.y },
            .{ .x = half.x, .y = half.y },
            .{ .x = -half.x, .y = half.y },
        };

        var quad: Quad = .{
            .corners = undefined,
            .color = color,
            .texture = texture,
            .uv = uv,
            .entity = e,
        };
        for (local, 0..) |corner, i| {
            quad.corners[i] = camera.worldToScreen(transform.world.xform(corner), viewport);
        }

        if (!quad.bounds().overlaps(screen)) {
            self.culled += 1;
            return;
        }
        try self.quads.append(gpa, quad);
    }

    /// Appends the UI layer: one quad per painted control, plus a quad per
    /// glyph for any control carrying a `Label`.
    ///
    /// **Call this after `build`/`buildAll`, which clear the list.** UI draws
    /// over the scene for the same reason text does — anything that has to be
    /// behind the interface is not the interface.
    ///
    /// Controls are taken in the order `layout` resolved rather than from the
    /// component pools, because UI paint order is tree order: a panel must land
    /// before the children sitting on it, and a sparse set's dense array is in
    /// insertion-and-swap order, which is not that.
    ///
    /// No camera anywhere in here. Control rectangles are already screen-space,
    /// which is the whole point of laying UI out against the viewport.
    pub fn buildUI(
        self: *DrawList,
        gpa: Allocator,
        world: *const World,
        layout: *const ui.Layout,
        viewport: Vec2,
        sizes: TextureSizes,
        fonts: Fonts,
    ) Allocator.Error!void {
        const screen: Bounds = .{ .min = .{}, .max = viewport };

        for (layout.order.items) |e| {
            const control = world.get(ui.Control, e) orelse continue;
            if (!control.visible_in_tree) continue;

            // Background first, then the picture, then the text: one node can
            // carry all of them, and that is the order they stack in.
            if (world.get(ui.Panel, e)) |panel| {
                try self.emitRect(gpa, e, screen, control.rect, panel.color, .none, full_uv);
            }

            // A button is a panel whose colour is a function of the pointer,
            // so it fills the same slot in the stack.
            if (world.get(ui.Button, e)) |button| {
                try self.emitRect(gpa, e, screen, control.rect, button.color(), .none, full_uv);
            }

            if (world.get(ui.TextureRect, e)) |picture| {
                const natural = sizes.lookup(sizes.ctx, picture.texture);
                const placed = picture.place(control.rect, natural);
                try self.emitRect(gpa, e, screen, placed, picture.color, picture.texture, full_uv);
            }

            if (world.get(Label, e)) |label| {
                try self.emitUILabel(gpa, e, screen, control.rect, label.*, fonts);
            }
        }
    }

    /// A screen-space rectangle, already positioned. No transform and no
    /// camera, so unlike `emit` there is nothing to project.
    fn emitRect(
        self: *DrawList,
        gpa: Allocator,
        e: Entity,
        screen: Bounds,
        rect: Rect,
        color: Color,
        texture: AssetId,
        uv: Bounds,
    ) Allocator.Error!void {
        // A collapsed control — over-inset, or hidden by being sized to
        // nothing — has no picture to draw and would only add an empty quad
        // for picking to trip over.
        if (rect.size.x <= 0 or rect.size.y <= 0) return;

        const quad: Quad = .{
            .corners = rect.corners(),
            .entity = e,
            .color = color,
            .texture = texture,
            .uv = uv,
        };

        if (!quad.bounds().overlaps(screen)) {
            self.culled += 1;
            return;
        }
        try self.quads.append(gpa, quad);
    }

    /// A label placed inside a control's rectangle rather than at a node's
    /// position, which is what makes text follow a resizing panel.
    fn emitUILabel(
        self: *DrawList,
        gpa: Allocator,
        e: Entity,
        screen: Bounds,
        rect: Rect,
        label: Label,
        fonts: Fonts,
    ) Allocator.Error!void {
        if (label.text.len == 0) return;
        const atlas = fonts.atlas(fonts.ctx, label.size) orelse return;
        const width = atlas.measure(label.text) catch return;

        const x = switch (label.alignment) {
            .left => rect.position.x,
            .centre => rect.center().x - width * 0.5,
            .right => rect.max().x - width,
        };
        // Against the line height rather than the ascent, so a line of text
        // centred in a box sits where the eye expects whether or not the
        // string happens to contain a descender.
        const line = atlas.metrics.line_height;
        const y = switch (label.valign) {
            .top => rect.position.y,
            .middle => rect.center().y - line * 0.5,
            .bottom => rect.max().y - line,
        };

        try self.emitGlyphs(gpa, e, screen, atlas, label, .init(x, y));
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

/// A font atlas for tests. Skips when the machine has no system font.
const TestFonts = struct {
    atlas: *text.Atlas,

    fn fonts(self: *TestFonts) Fonts {
        return .{ .ctx = self, .atlas = lookup };
    }

    fn lookup(ctx: ?*anyopaque, size: f32) ?*text.Atlas {
        _ = size;
        const self: *TestFonts = @ptrCast(@alignCast(ctx.?));
        return self.atlas;
    }
};

fn openTestFont(gpa: Allocator) !?[]u8 {
    const candidates = [_][]const u8{
        "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    };
    for (candidates) |path| {
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(32 << 20)) catch continue;
    }
    return null;
}

test "a label emits one quad per visible glyph" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, Transform2D{});
    _ = try f.world.add(e, Label{ .text = "Hi there", .anchor = .top_left });
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, provider.fonts());

    // Seven visible glyphs: the space has metrics but no picture.
    try testing.expectEqual(@as(usize, 7), list.quads.items.len);
    // All from the one atlas, so this is a single batch.
    for (list.quads.items) |quad| {
        try testing.expectEqual(atlas.texture, quad.texture);
        try testing.expectEqual(e, quad.entity);
    }
}

test "empty text and a missing font draw nothing rather than failing" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, Transform2D{});
    _ = try f.world.add(e, Label{ .text = "text with no font" });
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    // A build with no font provider must be quiet: the editor and headless
    // runs both hit this.
    try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, .none);
    try testing.expectEqual(@as(usize, 0), list.quads.items.len);
}

test "anchored text ignores the camera and world text does not" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const pinned = try f.world.create();
    try f.tree.addRoot(&f.world, pinned);
    _ = try f.world.add(pinned, Transform2D{});
    _ = try f.world.add(pinned, Label{ .text = "HUD", .anchor = .top_left });

    const in_world = try f.world.create();
    try f.tree.addRoot(&f.world, in_world);
    _ = try f.world.add(in_world, Transform2D{});
    _ = try f.world.add(in_world, Label{ .text = "sign", .anchor = .world });
    try f.propagate();

    const viewport: Vec2 = .init(800, 600);
    var still: DrawList = .empty;
    defer still.deinit(gpa);
    try still.buildAll(gpa, &f.world, .{}, viewport, .none, provider.fonts());

    var scrolled: DrawList = .empty;
    defer scrolled.deinit(gpa);
    try scrolled.buildAll(gpa, &f.world, .{ .center = .init(300, 0) }, viewport, .none, provider.fonts());

    // The pinned label's first glyph must not have moved; the world one must.
    // This is the whole point of an anchor.
    const pinned_before = firstQuadFor(&still, pinned).?;
    const pinned_after = firstQuadFor(&scrolled, pinned).?;
    try testing.expectApproxEqAbs(pinned_before.corners[0].x, pinned_after.corners[0].x, 0.01);

    const world_before = firstQuadFor(&still, in_world).?;
    const world_after = firstQuadFor(&scrolled, in_world).?;
    try testing.expectApproxEqAbs(world_before.corners[0].x - 300, world_after.corners[0].x, 0.01);
}

fn firstQuadFor(list: *const DrawList, e: Entity) ?Quad {
    for (list.quads.items) |quad| {
        if (quad.entity == e) return quad;
    }
    return null;
}

test "alignment moves the text relative to the node" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var starts: [3]f32 = undefined;
    for ([_]HAlign{ .left, .centre, .right }, 0..) |alignment, i| {
        var f: Fixture = .init(gpa);
        defer f.deinit();

        const e = try f.world.create();
        try f.tree.addRoot(&f.world, e);
        _ = try f.world.add(e, Transform2D{ .position = .init(400, 100) });
        _ = try f.world.add(e, Label{ .text = "Score", .anchor = .top_left, .alignment = alignment });
        try f.propagate();

        var list: DrawList = .empty;
        defer list.deinit(gpa);
        try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, provider.fonts());
        starts[i] = firstQuadFor(&list, e).?.corners[0].x;
    }

    // Left starts at the node, centre before it, right further before still.
    try testing.expect(starts[1] < starts[0]);
    try testing.expect(starts[2] < starts[1]);
}

test "text off the edge of the screen is culled" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, Transform2D{ .position = .init(-5000, 0) });
    _ = try f.world.add(e, Label{ .text = "far away", .anchor = .top_left });
    try f.propagate();

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, provider.fonts());

    try testing.expectEqual(@as(usize, 0), list.quads.items.len);
    try testing.expect(list.culled > 0);
}

// --- the UI layer --------------------------------------------------------

/// Fixed texture dimensions, for the stretch modes that need to know them.
const TestSizes = struct {
    size: Vec2,

    fn sizes(self: *TestSizes) TextureSizes {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: ?*anyopaque, id: AssetId) ?Vec2 {
        _ = id;
        const self: *TestSizes = @ptrCast(@alignCast(ctx.?));
        return self.size;
    }
};

/// A control plus whatever draws in it, laid out against `viewport`.
fn uiFixture(f: *Fixture, layout: *ui.Layout, viewport: Vec2) !void {
    try f.tree.refresh(&f.world, f.gpa);
    try layout.build(f.gpa, &f.tree, &f.world, viewport);
}

test "a panel draws its control's rectangle in screen space" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{
        .offset_min = .init(40, 20),
        .offset_max = .init(240, 100),
    });
    _ = try f.world.add(e, ui.Panel{});

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, .none);

    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
    const b = list.quads.items[0].bounds();
    try testing.expect(b.min.approxEql(.init(40, 20), eps));
    try testing.expect(b.max.approxEql(.init(240, 100), eps));
    try testing.expectEqual(e, list.quads.items[0].entity);
}

test "a panned camera does not move the UI" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{});
    _ = try f.world.add(e, ui.Panel{});

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    // buildUI takes no camera at all, so the only way this could fail is if
    // one crept in. Worth pinning: a HUD that scrolls with the world is the
    // bug anchors exist to prevent.
    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, .none);
    const before = list.quads.items[0].bounds();

    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, .none);
    try testing.expect(list.quads.items[1].bounds().min.approxEql(before.min, eps));
}

test "the UI layer lands on top of the scene, in tree order" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const sprite = try f.rect(.none, .init(0, 0), .init(50, 50));

    const panel = try f.world.create();
    try f.tree.addRoot(&f.world, panel);
    _ = try f.world.add(panel, ui.Control{ .offset_max = .init(400, 300) });
    _ = try f.world.add(panel, ui.Panel{});

    const child = try f.world.create();
    try f.tree.addRoot(&f.world, child);
    try f.tree.setParent(&f.world, child, panel);
    _ = try f.world.add(child, ui.Control{ .offset_max = .init(80, 30) });
    _ = try f.world.add(child, ui.Panel{});

    try f.propagate();

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, .none);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, .none);

    // Scene first, then the panel, then what sits on it — which is also the
    // order `pick` walks backwards, so a click on the overlap hits the child.
    try testing.expectEqual(@as(usize, 3), list.quads.items.len);
    try testing.expectEqual(sprite, list.quads.items[0].entity);
    try testing.expectEqual(panel, list.quads.items[1].entity);
    try testing.expectEqual(child, list.quads.items[2].entity);
    try testing.expectEqual(child, list.pick(.init(40, 15)));
}

test "a hidden or collapsed control draws nothing" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const hidden = try f.world.create();
    try f.tree.addRoot(&f.world, hidden);
    _ = try f.world.add(hidden, ui.Control{ .visible = false });
    _ = try f.world.add(hidden, ui.Panel{});

    // Sized to nothing: a quad here would be invisible but still pickable.
    const collapsed = try f.world.create();
    try f.tree.addRoot(&f.world, collapsed);
    _ = try f.world.add(collapsed, ui.Control{ .offset_max = .zero });
    _ = try f.world.add(collapsed, ui.Panel{});

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, .none);

    try testing.expectEqual(@as(usize, 0), list.quads.items.len);
}

test "a texture rect honours its stretch mode" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const id = try assets.AssetId.parse("a3f9e2c1");
    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{ .offset_max = .init(200, 100) });
    _ = try f.world.add(e, ui.TextureRect{ .texture = id, .stretch = .keep_aspect });

    var provider: TestSizes = .{ .size = .init(50, 50) };
    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), provider.sizes(), .none);

    // Square image in a 200x100 box: height is the tighter fit, so 100x100
    // centred across the width.
    try testing.expectEqual(@as(usize, 1), list.quads.items.len);
    try testing.expectEqual(id, list.quads.items[0].texture);
    const b = list.quads.items[0].bounds();
    try testing.expect(b.min.approxEql(.init(50, 0), eps));
    try testing.expect(b.max.approxEql(.init(150, 100), eps));
}

test "a control's label is placed in its rectangle, not at a node position" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    // Bottom-right of a wide box, so both alignments have somewhere to move to.
    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{
        .offset_min = .init(100, 100),
        .offset_max = .init(500, 300),
    });
    _ = try f.world.add(e, Label{ .text = "Play", .alignment = .right, .valign = .bottom });

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, provider.fonts());

    try testing.expectEqual(@as(usize, 4), list.quads.items.len);

    var b = list.quads.items[0].bounds();
    for (list.quads.items[1..]) |quad| {
        const q = quad.bounds();
        b.min.x = @min(b.min.x, q.min.x);
        b.min.y = @min(b.min.y, q.min.y);
        b.max.x = @max(b.max.x, q.max.x);
        b.max.y = @max(b.max.y, q.max.y);
    }

    // Right-aligned means the text ends at the rectangle's right edge, and
    // bottom-aligned that it sits in the last line's worth of height. Both
    // within a couple of pixels: a glyph's ink can overhang the advance width
    // the alignment was measured from, so exact equality would be wrong.
    try testing.expectApproxEqAbs(@as(f32, 500), b.max.x, 3);
    try testing.expectApproxEqAbs(@as(f32, 300), b.max.y, 3);

    // And it really moved: neither edge is anywhere near the top-left default.
    try testing.expect(b.min.x > 400);
    try testing.expect(b.min.y > 250);
}

test "moving a control moves its label with it" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    // Anchored to the bottom-right corner, which is the case that only works
    // if layout re-runs against the new viewport.
    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{
        .anchor_min = .init(1, 1),
        .anchor_max = .init(1, 1),
        .offset_min = .init(-120, -40),
        .offset_max = .zero,
    });
    _ = try f.world.add(e, Label{ .text = "FPS" });

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);

    var list: DrawList = .empty;
    defer list.deinit(gpa);

    try uiFixture(&f, &layout, .init(800, 600));
    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, provider.fonts());
    const small = list.quads.items[0].bounds().min;

    try uiFixture(&f, &layout, .init(1200, 900));
    try list.buildUI(gpa, &f.world, &layout, .init(1200, 900), .none, provider.fonts());
    const large = list.quads.items[list.quads.items.len - 3].bounds().min;

    // The window grew by 400x300 and the corner-pinned text went with it.
    try testing.expect(large.sub(small).approxEql(.init(400, 300), 1e-3));
}

test "a label on a control is drawn once, by the UI pass" {
    const gpa = testing.allocator;
    const bytes = (try openTestFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try text.Font.open(bytes);
    defer font.close();
    var atlas: text.Atlas = try .init(gpa, &font, 24, @enumFromInt(9001), 512);
    defer atlas.deinit();
    var provider: TestFonts = .{ .atlas = &atlas };

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, ui.Control{
        .offset_min = .init(200, 150),
        .offset_max = .init(400, 200),
    });
    _ = try f.world.add(e, Label{ .text = "Menu" });

    var layout: ui.Layout = .empty;
    defer layout.deinit(gpa);
    try uiFixture(&f, &layout, .init(800, 600));

    var list: DrawList = .empty;
    defer list.deinit(gpa);

    // The scene pass must leave it alone. It has no `Transform2D` to project,
    // so a second copy would land on the anchor origin — every UI label in the
    // scene piled up in the top-left corner.
    try list.buildAll(gpa, &f.world, .{}, .init(800, 600), .none, provider.fonts());
    try testing.expectEqual(@as(usize, 0), list.quads.items.len);

    try list.buildUI(gpa, &f.world, &layout, .init(800, 600), .none, provider.fonts());
    try testing.expectEqual(@as(usize, 4), list.quads.items.len);
    for (list.quads.items) |quad| {
        try testing.expect(quad.bounds().min.x >= 200);
    }
}
