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
