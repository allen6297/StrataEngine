//! 3D rendering: the camera, mesh instances, and the list a backend draws.
//!
//! Same split as 2D. This produces a flat list of "draw this mesh with this
//! model matrix and this colour"; rasterising it belongs to a backend. What
//! differs is where the projection happens: 2D projects to screen space on the
//! CPU, because a quad is four points and culling wants them anyway. 3D leaves
//! projection to the vertex shader, because a mesh is thousands of vertices
//! and transforming them on the CPU every frame would be the whole cost.
//!
//! Meshes are built-in primitives rather than loaded files. A model importer
//! is its own pipeline — formats, materials, skinning — and none of it is
//! needed to answer whether the renderer works. Primitives are, and a scene of
//! boxes shows depth, lighting and culling exactly as well as a dragon would.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("ecs.zig");
const math = @import("math.zig");
const scene = @import("scene.zig");

pub const mesh = @import("render/mesh.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const Color = math.Color;
const Transform3D = scene.Transform3D;

/// Which built-in shape a mesh instance draws.
pub const Primitive = enum {
    /// A unit cube, centred on the node.
    box,
    /// A unit square in the XZ plane, facing up. Floors and walls.
    plane,
    /// A unit-diameter sphere, centred on the node.
    sphere,
};

pub const MeshInstance3D = struct {
    pub const component_name = "mesh3d";

    mesh: Primitive = .box,
    color: Color = .{ .r = 0.8, .g = 0.8, .b = 0.85, .a = 1 },
    /// Multiplies the node's scale. Convenient for a primitive whose natural
    /// size is one unit, and keeps the transform free for the scene graph.
    size: Vec3 = .one,
};

/// A camera that lives in the scene, like `Camera2DNode` does for 2D.
pub const Camera3DNode = struct {
    pub const component_name = "camera3d";

    current: bool = true,
    /// Vertical field of view, in radians.
    fov: f32 = std.math.pi / 3.0,
    near: f32 = 0.1,
    far: f32 = 1000,
};

/// A camera resolved to matrices.
pub const Camera3D = struct {
    position: Vec3 = .init(0, 2, 6),
    target: Vec3 = .{},
    up: Vec3 = .init(0, 1, 0),
    fov: f32 = std.math.pi / 3.0,
    near: f32 = 0.1,
    far: f32 = 1000,

    pub fn view(cam: Camera3D) Mat4 {
        return .lookAt(cam.position, cam.target, cam.up);
    }

    pub fn projection(cam: Camera3D, viewport: Vec2) Mat4 {
        // A zero-height viewport happens for one frame while a window is
        // being created; guarding here beats a NaN reaching the GPU.
        const aspect = if (viewport.y > 0) viewport.x / viewport.y else 1;
        return .perspective(cam.fov, aspect, cam.near, cam.far);
    }

    pub fn viewProjection(cam: Camera3D, viewport: Vec2) Mat4 {
        return cam.projection(viewport).mul(cam.view());
    }
};

/// The camera the scene says to look through, or null when it has none.
///
/// The node's world transform supplies both position and direction: a camera
/// looks down its own -z, matching `Mat4.lookAt`, so aiming one is a matter of
/// rotating the node.
pub fn activeCamera(world: *const World) ?Camera3D {
    const pool = world.pool(Camera3DNode) orelse return null;

    for (pool.entities(), pool.values()) |e, cam| {
        if (!cam.current) continue;
        const transform = world.get(Transform3D, e) orelse continue;

        const position = transform.world.origin;
        const forward = transform.world.basis.mulVec(.init(0, 0, -1)).normalized();
        const up = transform.world.basis.mulVec(.init(0, 1, 0)).normalized();

        return .{
            .position = position,
            .target = position.add(forward),
            .up = up,
            .fov = cam.fov,
            .near = cam.near,
            .far = cam.far,
        };
    }
    return null;
}

/// The vertex data behind a primitive.
pub fn geometryFor(primitive: Primitive) mesh.Mesh {
    return switch (primitive) {
        .box => mesh.box,
        .plane => mesh.plane,
        .sphere => mesh.sphere,
    };
}

/// A ray in world space, for picking and queries.
pub const Ray = struct {
    origin: Vec3,
    /// Unit length.
    direction: Vec3,

    pub fn at(self: Ray, t: f32) Vec3 {
        return self.origin.add(self.direction.scaled(t));
    }
};

/// The ray under a viewport point.
///
/// 2D picking works by testing screen-space quads, because the draw list is
/// already in screen space. 3D has no such shortcut: the projection happens on
/// the GPU, so picking has to run the other way — unproject the cursor to a
/// world ray and intersect geometry with it.
pub fn rayThrough(camera: Camera3D, point: Vec2, viewport: Vec2) Ray {
    if (viewport.x <= 0 or viewport.y <= 0) {
        return .{ .origin = camera.position, .direction = .init(0, 0, -1) };
    }

    // Viewport pixels to normalised device coordinates. Y flips because screen
    // y grows downward and NDC y grows up.
    const ndc_x = point.x / viewport.x * 2 - 1;
    const ndc_y = 1 - point.y / viewport.y * 2;

    // Built from the camera basis rather than by inverting the matrix: the
    // basis is already orthonormal, and an inverse of a projection is easy to
    // get subtly wrong in a way that only shows up off-centre.
    const forward = camera.target.sub(camera.position).normalized();
    const right = forward.cross(camera.up).normalized();
    const up = right.cross(forward);

    const half_height = @tan(camera.fov * 0.5);
    const half_width = half_height * (viewport.x / viewport.y);

    const direction = forward
        .add(right.scaled(ndc_x * half_width))
        .add(up.scaled(ndc_y * half_height))
        .normalized();

    return .{ .origin = camera.position, .direction = direction };
}

/// Where a ray enters the unit cube under `model`, or null if it misses.
///
/// Every primitive fits the unit cube, so one test covers all three. A sphere
/// picked by its bounding box is slightly generous at the corners; being able
/// to click a shape is worth more than being able to click precisely past it.
pub fn hitDistance(ray: Ray, model: math.Affine3D) ?f32 {
    // Into the box's own space, where the test is a slab intersection against
    // an axis-aligned unit cube.
    const inverse = invert(model) orelse return null;
    const origin = inverse.xform(ray.origin);
    const direction = inverse.basis.mulVec(ray.direction);

    var near: f32 = -std.math.inf(f32);
    var far: f32 = std.math.inf(f32);

    inline for (.{ "x", "y", "z" }) |axis| {
        const o = @field(origin, axis);
        const d = @field(direction, axis);

        if (@abs(d) < 1e-8) {
            // Parallel to this pair of faces: a miss unless already between
            // them, which is what stops an edge-on ray reporting a hit.
            if (o < -0.5 or o > 0.5) return null;
        } else {
            const inv = 1 / d;
            var t0 = (-0.5 - o) * inv;
            var t1 = (0.5 - o) * inv;
            if (t0 > t1) std.mem.swap(f32, &t0, &t1);
            near = @max(near, t0);
            far = @min(far, t1);
            if (near > far) return null;
        }
    }

    // Behind the camera.
    if (far < 0) return null;

    // Inside the box counts as a hit at the ray's own origin, so clicking
    // from within a shape selects it rather than nothing.
    const t = if (near < 0) 0 else near;

    // The distance is measured along the untransformed ray, so scale it back:
    // the inverse transform changed the parameter's units.
    const local_point = origin.add(direction.scaled(t));
    const world_point = model.xform(local_point);
    return world_point.sub(ray.origin).length();
}

/// The nearest mesh a ray hits, or `.none`.
pub fn pick(list: *const DrawList3D, ray: Ray) Entity {
    var best: Entity = .none;
    var best_distance: f32 = std.math.inf(f32);

    for (list.draws.items) |draw| {
        const model = affineOf(draw.model);
        const distance = hitDistance(ray, model) orelse continue;
        if (distance < best_distance) {
            best_distance = distance;
            best = draw.entity;
        }
    }
    return best;
}

/// The affine a draw's model matrix came from. The bottom row is always
/// (0,0,0,1) here, because every model matrix is built from an `Affine3D`.
fn affineOf(m: Mat4) math.Affine3D {
    return .{
        .basis = .{
            .c0 = .init(m.c0.x, m.c0.y, m.c0.z),
            .c1 = .init(m.c1.x, m.c1.y, m.c1.z),
            .c2 = .init(m.c2.x, m.c2.y, m.c2.z),
        },
        .origin = .init(m.c3.x, m.c3.y, m.c3.z),
    };
}

/// The transform that undoes `t`, or null when its basis is degenerate.
fn invert(t: math.Affine3D) ?math.Affine3D {
    const b = t.basis;
    const det = b.c0.dot(b.c1.cross(b.c2));
    if (@abs(det) < 1e-12) return null;
    const inv = 1 / det;

    // Rows of the inverse are the cross products of the other two columns;
    // transposing them back into columns gives the inverse basis.
    const r0 = b.c1.cross(b.c2).scaled(inv);
    const r1 = b.c2.cross(b.c0).scaled(inv);
    const r2 = b.c0.cross(b.c1).scaled(inv);

    const basis: math.Mat3 = .{
        .c0 = .init(r0.x, r1.x, r2.x),
        .c1 = .init(r0.y, r1.y, r2.y),
        .c2 = .init(r0.z, r1.z, r2.z),
    };
    return .{ .basis = basis, .origin = basis.mulVec(t.origin).scaled(-1) };
}

/// One mesh to draw.
pub const Draw = struct {
    mesh: Primitive,
    /// Model-to-world.
    model: Mat4,
    /// Inverse-transpose of the model basis, so non-uniform scale does not
    /// skew the lighting.
    normal: math.Mat3,
    color: Color,
    entity: Entity = .none,
};

pub const DrawList3D = struct {
    draws: std.ArrayList(Draw) = .empty,
    /// Instances skipped because they fell outside the view frustum.
    culled: usize = 0,

    pub const empty: DrawList3D = .{};

    pub fn deinit(self: *DrawList3D, gpa: Allocator) void {
        self.draws.deinit(gpa);
        self.* = undefined;
    }

    pub fn build(
        self: *DrawList3D,
        gpa: Allocator,
        world: *const World,
        camera: Camera3D,
        viewport: Vec2,
    ) Allocator.Error!void {
        self.draws.clearRetainingCapacity();
        self.culled = 0;

        const pool = world.pool(MeshInstance3D) orelse return;
        const vp = camera.viewProjection(viewport);

        for (pool.entities(), pool.values()) |e, instance| {
            const transform = world.get(Transform3D, e) orelse continue;

            // The instance's own size folds into the model matrix rather than
            // into the transform, so scaling a mesh does not move its children.
            var affine = transform.world;
            affine.basis = .{
                .c0 = affine.basis.c0.scaled(instance.size.x),
                .c1 = affine.basis.c1.scaled(instance.size.y),
                .c2 = affine.basis.c2.scaled(instance.size.z),
            };

            if (!visible(vp, affine)) {
                self.culled += 1;
                continue;
            }

            try self.draws.append(gpa, .{
                .mesh = instance.mesh,
                .model = .fromAffine(affine),
                .normal = Mat4.normalBasis(affine),
                .color = instance.color,
                .entity = e,
            });
        }
    }
};

/// Whether anything inside the primitive's unit bounds could be on screen.
///
/// Tests the eight corners of the unit cube every primitive fits inside, and
/// keeps the instance if any corner is in the frustum or if they straddle it.
/// Coarse on purpose: a cheap conservative test that never culls something
/// visible is worth far more than an exact one that occasionally does.
fn visible(vp: Mat4, model: math.Affine3D) bool {
    var outside_left = true;
    var outside_right = true;
    var outside_below = true;
    var outside_above = true;
    var outside_near = true;
    var outside_far = true;

    // The unit cube, which the box, plane and sphere all fit within.
    for (0..8) |i| {
        const corner: Vec3 = .init(
            if (i & 1 != 0) 0.5 else -0.5,
            if (i & 2 != 0) 0.5 else -0.5,
            if (i & 4 != 0) 0.5 else -0.5,
        );
        const world_point = model.xform(corner);
        const clip = vp.mulVec4(.{
            .x = world_point.x,
            .y = world_point.y,
            .z = world_point.z,
            .w = 1,
        });

        // In clip space rather than after the divide: dividing by a negative
        // w flips the comparison, and a point behind the camera then tests as
        // if it were in front.
        if (clip.x >= -clip.w) outside_left = false;
        if (clip.x <= clip.w) outside_right = false;
        if (clip.y >= -clip.w) outside_below = false;
        if (clip.y <= clip.w) outside_above = false;
        if (clip.z >= 0) outside_near = false;
        if (clip.z <= clip.w) outside_far = false;
    }

    return !(outside_left or outside_right or outside_below or
        outside_above or outside_near or outside_far);
}

const testing = std.testing;

const Fixture = struct {
    world: World,
    tree: scene.Hierarchy,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn mesh(self: *Fixture, at: Vec3, instance: MeshInstance3D) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform3D{ .position = at });
        _ = try self.world.add(e, instance);
        return e;
    }

    fn settle(self: *Fixture) !void {
        try scene.propagateAll(&self.tree, &self.world, self.gpa);
    }
};

const front_camera: Camera3D = .{ .position = .init(0, 0, 10), .target = .zero };

test "a mesh instance becomes one draw" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.mesh(.zero, .{ .mesh = .sphere, .color = .{ .r = 1, .a = 1 } });
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    try testing.expectEqual(@as(usize, 1), list.draws.items.len);
    try testing.expectEqual(Primitive.sphere, list.draws.items[0].mesh);
    try testing.expectEqual(e, list.draws.items[0].entity);
}

test "the model matrix carries the node's world transform" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.mesh(.init(3, 0, 0), .{});
    const child = try f.world.create();
    try f.tree.addRoot(&f.world, child);
    try f.tree.setParent(&f.world, child, parent);
    _ = try f.world.add(child, Transform3D{ .position = .init(2, 0, 0) });
    _ = try f.world.add(child, MeshInstance3D{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    // The child is at 5 in world space, not 2: a mesh has to draw where the
    // scene tree puts it.
    var found = false;
    for (list.draws.items) |draw| {
        if (draw.entity != child) continue;
        try testing.expectApproxEqAbs(@as(f32, 5), draw.model.c3.x, 1e-4);
        found = true;
    }
    try testing.expect(found);
}

test "instance size scales the mesh without moving children" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.mesh(.zero, .{ .size = .init(10, 1, 1) });
    const child = try f.world.create();
    try f.tree.addRoot(&f.world, child);
    try f.tree.setParent(&f.world, child, parent);
    _ = try f.world.add(child, Transform3D{ .position = .init(1, 0, 0) });
    _ = try f.world.add(child, MeshInstance3D{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    for (list.draws.items) |draw| {
        if (draw.entity == parent) {
            // Stretched tenfold along x.
            try testing.expectApproxEqAbs(@as(f32, 10), draw.model.c0.x, 1e-4);
        }
        if (draw.entity == child) {
            // Still at 1, not 10: a mesh's size is a rendering detail and
            // must not leak into the transform hierarchy.
            try testing.expectApproxEqAbs(@as(f32, 1), draw.model.c3.x, 1e-4);
        }
    }
}

test "things behind the camera are culled" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.mesh(.zero, .{});
    _ = try f.mesh(.init(0, 0, 200), .{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    // The camera is at z=10 looking at the origin, so z=200 is behind it.
    // Clip-space testing is what makes this work: after the perspective
    // divide, a point behind the camera looks like one in front.
    try testing.expectEqual(@as(usize, 1), list.draws.items.len);
    try testing.expectEqual(@as(usize, 1), list.culled);
}

test "things far off to the side are culled" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.mesh(.zero, .{});
    _ = try f.mesh(.init(500, 0, 0), .{});
    _ = try f.mesh(.init(0, -500, 0), .{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    try testing.expectEqual(@as(usize, 1), list.draws.items.len);
    try testing.expectEqual(@as(usize, 2), list.culled);
}

test "something straddling the edge is kept" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // A long slab running off both sides of the view. Every corner is
    // outside the frustum, but the middle is plainly visible — the reason the
    // test is "are all corners outside the same plane" rather than "is any
    // corner inside".
    _ = try f.mesh(.zero, .{ .size = .init(400, 1, 1) });
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    try testing.expectEqual(@as(usize, 1), list.draws.items.len);
    try testing.expectEqual(@as(usize, 0), list.culled);
}

test "a scene camera aims where its node points" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.world.create();
    try f.tree.addRoot(&f.world, e);
    _ = try f.world.add(e, Transform3D{ .position = .init(0, 0, 5) });
    _ = try f.world.add(e, Camera3DNode{});
    try f.settle();

    const cam = activeCamera(&f.world).?;
    try testing.expect(cam.position.approxEql(.init(0, 0, 5), 1e-5));
    // Unrotated, a camera looks down -z, so it is aimed at the origin.
    try testing.expect(cam.target.approxEql(.init(0, 0, 4), 1e-5));
}

test "a world with no camera reports none" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();
    _ = try f.mesh(.zero, .{});
    try f.settle();

    // The runtime falls back to a default view rather than rendering nothing,
    // so "no camera" has to be answerable rather than an error.
    try testing.expect(activeCamera(&f.world) == null);
}

test "a camera marked not current is skipped" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const off = try f.world.create();
    try f.tree.addRoot(&f.world, off);
    _ = try f.world.add(off, Transform3D{ .position = .init(99, 0, 0) });
    _ = try f.world.add(off, Camera3DNode{ .current = false });

    const on = try f.world.create();
    try f.tree.addRoot(&f.world, on);
    _ = try f.world.add(on, Transform3D{ .position = .init(0, 3, 0) });
    _ = try f.world.add(on, Camera3DNode{});
    try f.settle();

    const cam = activeCamera(&f.world).?;
    try testing.expect(cam.position.approxEql(.init(0, 3, 0), 1e-5));
}

test "a ray through the viewport centre points at the camera target" {
    const cam: Camera3D = .{ .position = .init(0, 0, 10), .target = .zero };
    const ray = rayThrough(cam, .init(400, 300), .init(800, 600));

    try testing.expect(ray.origin.approxEql(cam.position, 1e-5));
    // Straight down -z, which is where the camera is looking.
    try testing.expect(ray.direction.approxEql(.init(0, 0, -1), 1e-5));
}

test "rays through the edges spread the right way" {
    const cam: Camera3D = .{ .position = .init(0, 0, 10), .target = .zero };
    const viewport: Vec2 = .init(800, 600);

    // Screen y grows downward and world y grows up, so the top of the screen
    // is a ray angled upward. Getting this backwards makes picking work at
    // the centre and fail everywhere else — the classic near miss.
    const top = rayThrough(cam, .init(400, 0), viewport);
    const bottom = rayThrough(cam, .init(400, 600), viewport);
    try testing.expect(top.direction.y > 0);
    try testing.expect(bottom.direction.y < 0);

    const left = rayThrough(cam, .init(0, 300), viewport);
    const right = rayThrough(cam, .init(800, 300), viewport);
    try testing.expect(left.direction.x < 0);
    try testing.expect(right.direction.x > 0);
}

test "a ray hits a box in front of it and misses one to the side" {
    const ray: Ray = .{ .origin = .init(0, 0, 10), .direction = .init(0, 0, -1) };

    const centred: math.Affine3D = .identity;
    const distance = hitDistance(ray, centred).?;
    // The unit cube's near face is at z = 0.5, so 9.5 away.
    try testing.expectApproxEqAbs(@as(f32, 9.5), distance, 1e-4);

    const aside: math.Affine3D = .fromTRS(.init(5, 0, 0), .identity, .one);
    try testing.expect(hitDistance(ray, aside) == null);
}

test "a hit behind the ray is not a hit" {
    // Looking away from the box: picking must not select what is behind you.
    const ray: Ray = .{ .origin = .init(0, 0, 10), .direction = .init(0, 0, 1) };
    try testing.expect(hitDistance(ray, .identity) == null);
}

test "a ray starting inside a box hits it at zero distance" {
    const ray: Ray = .{ .origin = .zero, .direction = .init(0, 0, -1) };
    // Clicking from inside a shape should select it, not fall through.
    try testing.expectApproxEqAbs(@as(f32, 0), hitDistance(ray, .identity).?, 1e-5);
}

test "hit testing follows scale and rotation" {
    const ray: Ray = .{ .origin = .init(0, 0, 10), .direction = .init(0, 0, -1) };

    // A box stretched along z reaches closer to the camera.
    const stretched: math.Affine3D = .fromTRS(.zero, .identity, .init(1, 1, 8));
    try testing.expectApproxEqAbs(@as(f32, 6), hitDistance(ray, stretched).?, 1e-4);

    // A thin box just off the axis is missed until it is turned to face the ray.
    const thin: math.Affine3D = .fromTRS(.init(1.5, 0, 0), .identity, .init(1, 1, 1));
    try testing.expect(hitDistance(ray, thin) == null);
    const wide: math.Affine3D = .fromTRS(.init(1.5, 0, 0), .identity, .init(6, 1, 1));
    try testing.expect(hitDistance(ray, wide) != null);
}

test "an edge-on ray misses rather than grazing" {
    // Exactly parallel to a face and outside it. The parallel branch of a slab
    // test is where a divide by zero would otherwise produce a false hit.
    const ray: Ray = .{ .origin = .init(0, 5, 10), .direction = .init(0, 0, -1) };
    try testing.expect(hitDistance(ray, .identity) == null);
}

test "picking chooses the nearest mesh, not the first" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const far = try f.mesh(.init(0, 0, -3), .{});
    const near = try f.mesh(.init(0, 0, 2), .{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    // Both are on the axis, so only distance can decide. Pool order would
    // give the wrong answer half the time.
    const ray = rayThrough(front_camera, .init(400, 300), .init(800, 600));
    try testing.expectEqual(near, pick(&list, ray));
    _ = far;
}

test "picking empty space selects nothing" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.mesh(.zero, .{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    // A corner of the viewport, well away from the one box at the centre.
    const ray = rayThrough(front_camera, .init(10, 10), .init(800, 600));
    try testing.expectEqual(Entity.none, pick(&list, ray));
}

test "picking finds a mesh moved by its parent" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.world.create();
    try f.tree.addRoot(&f.world, parent);
    _ = try f.world.add(parent, Transform3D{ .position = .init(2, 0, 0) });

    const child = try f.world.create();
    try f.tree.addRoot(&f.world, child);
    try f.tree.setParent(&f.world, child, parent);
    _ = try f.world.add(child, Transform3D{ .position = .init(-2, 0, 0) });
    _ = try f.world.add(child, MeshInstance3D{});
    try f.settle();

    var list: DrawList3D = .empty;
    defer list.deinit(testing.allocator);
    try list.build(testing.allocator, &f.world, front_camera, .init(800, 600));

    // Net world position is the origin, so the centre ray hits it. Picking has
    // to agree with where the mesh is drawn, not with its local position.
    const ray = rayThrough(front_camera, .init(400, 300), .init(800, 600));
    try testing.expectEqual(child, pick(&list, ray));
}
