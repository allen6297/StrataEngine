//! Minimal linear algebra for the transform hierarchy.
//!
//! Matrices are column-major and compose left-to-right the way transforms read:
//! `parent.mul(child)` maps child-local space into parent space.

const std = @import("std");

pub const Vec2 = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub const zero: Vec2 = .{};
    pub const one: Vec2 = .{ .x = 1, .y = 1 };

    pub fn init(x: f32, y: f32) Vec2 {
        return .{ .x = x, .y = y };
    }

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn scaled(v: Vec2, s: f32) Vec2 {
        return .{ .x = v.x * s, .y = v.y * s };
    }

    pub fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }

    pub fn approxEql(a: Vec2, b: Vec2, tol: f32) bool {
        return @abs(a.x - b.x) <= tol and @abs(a.y - b.y) <= tol;
    }
};

pub const Vec3 = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,

    pub const zero: Vec3 = .{};
    pub const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    pub fn scaled(v: Vec3, s: f32) Vec3 {
        return .{ .x = v.x * s, .y = v.y * s, .z = v.z * s };
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    pub fn length(v: Vec3) f32 {
        return @sqrt(v.dot(v));
    }

    pub fn normalized(v: Vec3) Vec3 {
        const len = v.length();
        return if (len == 0) .zero else v.scaled(1 / len);
    }

    pub fn approxEql(a: Vec3, b: Vec3, tol: f32) bool {
        return @abs(a.x - b.x) <= tol and
            @abs(a.y - b.y) <= tol and
            @abs(a.z - b.z) <= tol;
    }
};

/// Only used where a 4x4 matrix needs a column; there is no vector algebra on
/// it, because nothing in the engine works in four dimensions.
pub const Vec4 = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 0,
};

pub const Quat = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub const identity: Quat = .{};

    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        const n = axis.normalized();
        const half = radians * 0.5;
        const s = @sin(half);
        return .{ .x = n.x * s, .y = n.y * s, .z = n.z * s, .w = @cos(half) };
    }

    /// Applies `b` first, then `a` — matching matrix composition order.
    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn normalized(q: Quat) Quat {
        const len = @sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
        if (len == 0) return .identity;
        const inv = 1 / len;
        return .{ .x = q.x * inv, .y = q.y * inv, .z = q.z * inv, .w = q.w * inv };
    }
};

/// Linear RGBA, 0..1. Written in scene files as `(r, g, b, a)`.
pub const Color = struct {
    r: f32 = 1,
    g: f32 = 1,
    b: f32 = 1,
    a: f32 = 1,

    pub const white: Color = .{};
    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };

    pub fn init(r: f32, g: f32, b: f32, a: f32) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }
};

/// An axis-aligned rectangle, as a corner and an extent.
///
/// Position-and-size rather than min-and-max because that is how UI is
/// authored and how nearly everything reads it back; the far corner is one
/// addition away and `max` is there for the cases that want it. Sizes are
/// never negative — a rectangle whose far corner is behind its near one has no
/// area, and letting one exist would mean every consumer handling it.
pub const Rect = struct {
    position: Vec2 = .{},
    size: Vec2 = .{},

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .position = .init(x, y), .size = .init(@max(w, 0), @max(h, 0)) };
    }

    /// From two corners in any order, so a solver can subtract without first
    /// working out which way round the answer came out.
    pub fn fromCorners(a: Vec2, b: Vec2) Rect {
        return .{
            .position = .init(@min(a.x, b.x), @min(a.y, b.y)),
            .size = .init(@abs(b.x - a.x), @abs(b.y - a.y)),
        };
    }

    /// The far corner: bottom-right, with Y running down the screen.
    pub fn max(r: Rect) Vec2 {
        return r.position.add(r.size);
    }

    pub fn center(r: Rect) Vec2 {
        return r.position.add(r.size.scaled(0.5));
    }

    pub fn contains(r: Rect, p: Vec2) bool {
        return p.x >= r.position.x and p.y >= r.position.y and
            p.x <= r.position.x + r.size.x and p.y <= r.position.y + r.size.y;
    }

    /// Shrinks by `by.x` at each side and `by.y` at top and bottom.
    ///
    /// One vector rather than four edges: padding that differs per side is a
    /// rarer want than padding that does not, and four fields to fill in for
    /// the common case is the wrong trade. A negative component grows the
    /// rectangle, which costs nothing to allow.
    pub fn inset(r: Rect, by: Vec2) Rect {
        return .init(
            r.position.x + by.x,
            r.position.y + by.y,
            r.size.x - by.x * 2,
            r.size.y - by.y * 2,
        );
    }

    /// Top-left, top-right, bottom-right, bottom-left — the order a `Quad`
    /// wants its corners in, so a rectangle can be drawn without reordering.
    pub fn corners(r: Rect) [4]Vec2 {
        const far = r.max();
        return .{
            r.position,
            .init(far.x, r.position.y),
            far,
            .init(r.position.x, far.y),
        };
    }

    pub fn approxEql(a: Rect, b: Rect, tol: f32) bool {
        return a.position.approxEql(b.position, tol) and a.size.approxEql(b.size, tol);
    }
};

/// A 3x3 matrix held as three column vectors.
pub const Mat3 = struct {
    c0: Vec3 = .{ .x = 1 },
    c1: Vec3 = .{ .y = 1 },
    c2: Vec3 = .{ .z = 1 },

    pub const identity: Mat3 = .{};

    pub fn mulVec(m: Mat3, v: Vec3) Vec3 {
        return m.c0.scaled(v.x).add(m.c1.scaled(v.y)).add(m.c2.scaled(v.z));
    }

    pub fn mul(a: Mat3, b: Mat3) Mat3 {
        return .{
            .c0 = a.mulVec(b.c0),
            .c1 = a.mulVec(b.c1),
            .c2 = a.mulVec(b.c2),
        };
    }

    /// Rotation from `q` with each column then scaled by the matching axis.
    pub fn fromQuatScale(q: Quat, s: Vec3) Mat3 {
        const n = q.normalized();
        const xx = n.x * n.x;
        const yy = n.y * n.y;
        const zz = n.z * n.z;
        const xy = n.x * n.y;
        const xz = n.x * n.z;
        const yz = n.y * n.z;
        const wx = n.w * n.x;
        const wy = n.w * n.y;
        const wz = n.w * n.z;

        return .{
            .c0 = Vec3.init(1 - 2 * (yy + zz), 2 * (xy + wz), 2 * (xz - wy)).scaled(s.x),
            .c1 = Vec3.init(2 * (xy - wz), 1 - 2 * (xx + zz), 2 * (yz + wx)).scaled(s.y),
            .c2 = Vec3.init(2 * (xz + wy), 2 * (yz - wx), 1 - 2 * (xx + yy)).scaled(s.z),
        };
    }
};

/// A 2D affine transform: two basis columns plus a translation.
pub const Affine2D = struct {
    x: Vec2 = .{ .x = 1 },
    y: Vec2 = .{ .y = 1 },
    origin: Vec2 = .{},

    pub const identity: Affine2D = .{};

    pub fn fromTRS(position: Vec2, angle: f32, scale: Vec2) Affine2D {
        const c = @cos(angle);
        const s = @sin(angle);
        return .{
            .x = Vec2.init(c, s).scaled(scale.x),
            .y = Vec2.init(-s, c).scaled(scale.y),
            .origin = position,
        };
    }

    /// Rotates and scales `v` without translating it.
    pub fn basisXform(t: Affine2D, v: Vec2) Vec2 {
        return t.x.scaled(v.x).add(t.y.scaled(v.y));
    }

    pub fn xform(t: Affine2D, v: Vec2) Vec2 {
        return t.basisXform(v).add(t.origin);
    }

    /// `a.mul(b)` is "apply b, then a".
    pub fn mul(a: Affine2D, b: Affine2D) Affine2D {
        return .{
            .x = a.basisXform(b.x),
            .y = a.basisXform(b.y),
            .origin = a.xform(b.origin),
        };
    }

    /// The angle the basis rotates by, ignoring scale.
    ///
    /// Only meaningful for a basis built from `fromTRS`; a sheared one has no
    /// single rotation, and nothing in the engine produces shear.
    pub fn rotation(t: Affine2D) f32 {
        return std.math.atan2(t.x.y, t.x.x);
    }

    /// The transform that undoes this one.
    ///
    /// Returns identity for a degenerate basis rather than infinities: a zero
    /// scale is something a user can type into the inspector, and it should
    /// leave a child where it is rather than send it to NaN.
    pub fn inverse(t: Affine2D) Affine2D {
        const det = t.x.x * t.y.y - t.y.x * t.x.y;
        if (@abs(det) < 1e-12) return .identity;
        const inv = 1 / det;

        // Inverse of the 2x2 basis, held column-wise like the forward one.
        const bx: Vec2 = .init(t.y.y * inv, -t.x.y * inv);
        const by: Vec2 = .init(-t.y.x * inv, t.x.x * inv);
        return .{
            .x = bx,
            .y = by,
            .origin = bx.scaled(-t.origin.x).add(by.scaled(-t.origin.y)),
        };
    }

    pub fn approxEql(a: Affine2D, b: Affine2D, tol: f32) bool {
        return a.x.approxEql(b.x, tol) and
            a.y.approxEql(b.y, tol) and
            a.origin.approxEql(b.origin, tol);
    }
};

/// A 3D affine transform: a 3x3 basis plus a translation.
/// A 4x4 matrix, column-major, for projection and the view chain.
///
/// Separate from `Affine3D` on purpose: an affine transform cannot express a
/// perspective divide, and widening every transform to 4x4 to accommodate the
/// one place that needs it would cost a row of arithmetic everywhere else.
pub const Mat4 = struct {
    /// Columns, so `c3` is the translation. Matches what the GPU expects, so
    /// uploading is a memcpy rather than a transpose.
    c0: Vec4 = .{ .x = 1 },
    c1: Vec4 = .{ .y = 1 },
    c2: Vec4 = .{ .z = 1 },
    c3: Vec4 = .{ .w = 1 },

    pub const identity: Mat4 = .{};

    pub fn fromAffine(t: Affine3D) Mat4 {
        return .{
            .c0 = .{ .x = t.basis.c0.x, .y = t.basis.c0.y, .z = t.basis.c0.z, .w = 0 },
            .c1 = .{ .x = t.basis.c1.x, .y = t.basis.c1.y, .z = t.basis.c1.z, .w = 0 },
            .c2 = .{ .x = t.basis.c2.x, .y = t.basis.c2.y, .z = t.basis.c2.z, .w = 0 },
            .c3 = .{ .x = t.origin.x, .y = t.origin.y, .z = t.origin.z, .w = 1 },
        };
    }

    /// `a.mul(b)` is "apply b, then a", matching `Affine3D.mul`.
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        return .{
            .c0 = a.mulVec4(b.c0),
            .c1 = a.mulVec4(b.c1),
            .c2 = a.mulVec4(b.c2),
            .c3 = a.mulVec4(b.c3),
        };
    }

    pub fn mulVec4(m: Mat4, v: Vec4) Vec4 {
        return .{
            .x = m.c0.x * v.x + m.c1.x * v.y + m.c2.x * v.z + m.c3.x * v.w,
            .y = m.c0.y * v.x + m.c1.y * v.y + m.c2.y * v.z + m.c3.y * v.w,
            .z = m.c0.z * v.x + m.c1.z * v.y + m.c2.z * v.z + m.c3.z * v.w,
            .w = m.c0.w * v.x + m.c1.w * v.y + m.c2.w * v.z + m.c3.w * v.w,
        };
    }

    /// Transforms a point and divides through by w, which is what makes the
    /// result comparable to what the GPU rasterises.
    pub fn project(m: Mat4, p: Vec3) Vec3 {
        const v = m.mulVec4(.{ .x = p.x, .y = p.y, .z = p.z, .w = 1 });
        if (v.w == 0) return .{};
        return .init(v.x / v.w, v.y / v.w, v.z / v.w);
    }

    /// Right-handed perspective onto a [0, 1] depth range.
    ///
    /// Zero-to-one rather than the OpenGL -1..1, because that is what Vulkan,
    /// Metal and D3D all use, and SDL_GPU targets those three.
    pub fn perspective(fov_y: f32, aspect: f32, near: f32, far: f32) Mat4 {
        const f = 1 / @tan(fov_y * 0.5);
        return .{
            .c0 = .{ .x = f / aspect },
            .c1 = .{ .y = f },
            .c2 = .{ .z = far / (near - far), .w = -1 },
            .c3 = .{ .z = near * far / (near - far), .w = 0 },
        };
    }

    /// A view matrix looking from `eye` at `target`.
    ///
    /// Right-handed, so the camera looks down its own -z. That is the
    /// convention `perspective` above assumes, and mixing the two is the
    /// classic way to get a scene that renders inside out.
    pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
        const forward = target.sub(eye).normalized();
        const right = forward.cross(up).normalized();
        const true_up = right.cross(forward);

        // The inverse of the camera's own transform, built directly: for an
        // orthonormal basis the inverse is the transpose, and the translation
        // is the negated dot with each axis.
        return .{
            .c0 = .{ .x = right.x, .y = true_up.x, .z = -forward.x, .w = 0 },
            .c1 = .{ .x = right.y, .y = true_up.y, .z = -forward.y, .w = 0 },
            .c2 = .{ .x = right.z, .y = true_up.z, .z = -forward.z, .w = 0 },
            .c3 = .{
                .x = -right.dot(eye),
                .y = -true_up.dot(eye),
                .z = forward.dot(eye),
                .w = 1,
            },
        };
    }

    /// The inverse-transpose of the upper 3x3, for transforming normals.
    ///
    /// Needed because non-uniform scale skews normals: scaling a cube flat and
    /// using the model matrix on its normals leaves them no longer
    /// perpendicular to the surface, and the lighting goes wrong in a way that
    /// looks like a shading bug rather than a maths one.
    pub fn normalBasis(t: Affine3D) Mat3 {
        const b = t.basis;
        const det = b.c0.dot(b.c1.cross(b.c2));
        if (@abs(det) < 1e-12) return .identity;
        const inv = 1 / det;

        // Adjugate transposed, which for a 3x3 is the cross products of the
        // other two columns.
        return .{
            .c0 = b.c1.cross(b.c2).scaled(inv),
            .c1 = b.c2.cross(b.c0).scaled(inv),
            .c2 = b.c0.cross(b.c1).scaled(inv),
        };
    }
};

pub const Affine3D = struct {
    basis: Mat3 = .identity,
    origin: Vec3 = .{},

    pub const identity: Affine3D = .{};

    pub fn fromTRS(position: Vec3, rotation: Quat, scale: Vec3) Affine3D {
        return .{ .basis = .fromQuatScale(rotation, scale), .origin = position };
    }

    pub fn xform(t: Affine3D, v: Vec3) Vec3 {
        return t.basis.mulVec(v).add(t.origin);
    }

    /// `a.mul(b)` is "apply b, then a".
    pub fn mul(a: Affine3D, b: Affine3D) Affine3D {
        return .{
            .basis = a.basis.mul(b.basis),
            .origin = a.xform(b.origin),
        };
    }

    pub fn approxEql(a: Affine3D, b: Affine3D, tol: f32) bool {
        return a.basis.c0.approxEql(b.basis.c0, tol) and
            a.basis.c1.approxEql(b.basis.c1, tol) and
            a.basis.c2.approxEql(b.basis.c2, tol) and
            a.origin.approxEql(b.origin, tol);
    }
};

const testing = std.testing;
const eps = 1e-5;

test "2D identity leaves points alone" {
    const p = Vec2.init(3, -7);
    try testing.expect(Affine2D.identity.xform(p).approxEql(p, eps));
}

test "2D TRS applies scale, then rotation, then translation" {
    const t: Affine2D = .fromTRS(.init(10, 20), std.math.pi / 2.0, .init(2, 3));
    // (1,0) scales to (2,0), rotates a quarter turn to (0,2), translates to (10,22).
    try testing.expect(t.xform(.init(1, 0)).approxEql(.init(10, 22), eps));
    // (0,1) scales to (0,3), rotates to (-3,0), translates to (7,20).
    try testing.expect(t.xform(.init(0, 1)).approxEql(.init(7, 20), eps));
}

test "2D composition equals applying each transform in turn" {
    const parent: Affine2D = .fromTRS(.init(5, 0), 0.7, .init(2, 2));
    const child: Affine2D = .fromTRS(.init(-1, 4), -0.3, .init(0.5, 1.5));
    const combined = parent.mul(child);

    for ([_]Vec2{ .init(0, 0), .init(1, 0), .init(0, 1), .init(-3, 8) }) |p| {
        try testing.expect(combined.xform(p).approxEql(parent.xform(child.xform(p)), eps));
    }
}

test "2D composition is associative and identity is neutral" {
    const a: Affine2D = .fromTRS(.init(1, 2), 0.4, .init(1.5, 0.5));
    const b: Affine2D = .fromTRS(.init(-3, 1), 1.1, .init(2, 2));
    const c: Affine2D = .fromTRS(.init(0, 6), -0.9, .init(1, 3));

    try testing.expect(a.mul(b).mul(c).approxEql(a.mul(b.mul(c)), eps));
    try testing.expect(a.mul(.identity).approxEql(a, eps));
    try testing.expect(Affine2D.identity.mul(a).approxEql(a, eps));
}

test "3D identity leaves points alone" {
    const p = Vec3.init(3, -7, 2);
    try testing.expect(Affine3D.identity.xform(p).approxEql(p, eps));
}

test "3D TRS rotates about an axis" {
    // A quarter turn about +Z takes (1,0,0) to (0,1,0).
    const t: Affine3D = .fromTRS(.zero, .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0), .one);
    try testing.expect(t.xform(.init(1, 0, 0)).approxEql(.init(0, 1, 0), eps));
    try testing.expect(t.xform(.init(0, 1, 0)).approxEql(.init(-1, 0, 0), eps));
    try testing.expect(t.xform(.init(0, 0, 1)).approxEql(.init(0, 0, 1), eps));
}

test "3D composition equals applying each transform in turn" {
    const parent: Affine3D = .fromTRS(
        .init(1, 2, 3),
        .fromAxisAngle(.init(0, 1, 0), 0.6),
        .init(2, 2, 2),
    );
    const child: Affine3D = .fromTRS(
        .init(-4, 0, 1),
        .fromAxisAngle(.init(1, 1, 0), -1.2),
        .init(0.5, 1, 1.5),
    );
    const combined = parent.mul(child);

    for ([_]Vec3{ .zero, .init(1, 0, 0), .init(0, 1, 0), .init(0, 0, 1), .init(-2, 5, 9) }) |p| {
        try testing.expect(combined.xform(p).approxEql(parent.xform(child.xform(p)), eps));
    }
}

test "3D composition is associative and identity is neutral" {
    const a: Affine3D = .fromTRS(.init(1, 0, 0), .fromAxisAngle(.init(1, 0, 0), 0.3), .init(2, 1, 1));
    const b: Affine3D = .fromTRS(.init(0, 5, 0), .fromAxisAngle(.init(0, 1, 0), 1.4), .one);
    const c: Affine3D = .fromTRS(.init(0, 0, 2), .fromAxisAngle(.init(0, 0, 1), -0.8), .init(1, 3, 1));

    try testing.expect(a.mul(b).mul(c).approxEql(a.mul(b.mul(c)), 1e-4));
    try testing.expect(a.mul(.identity).approxEql(a, eps));
    try testing.expect(Affine3D.identity.mul(a).approxEql(a, eps));
}

test "quaternion product matches composed rotation matrices" {
    const qa: Quat = .fromAxisAngle(.init(0, 0, 1), 0.9);
    const qb: Quat = .fromAxisAngle(.init(1, 0, 0), -0.4);

    const from_quat: Mat3 = .fromQuatScale(qa.mul(qb), .one);
    const from_mats = Mat3.fromQuatScale(qa, .one).mul(.fromQuatScale(qb, .one));

    try testing.expect(from_quat.c0.approxEql(from_mats.c0, eps));
    try testing.expect(from_quat.c1.approxEql(from_mats.c1, eps));
    try testing.expect(from_quat.c2.approxEql(from_mats.c2, eps));
}

test "an affine inverse undoes the transform" {
    const t: Affine2D = .fromTRS(.init(12, -4), 0.9, .init(2, 3));
    const back = t.inverse();

    // Round-tripping a point is the property that matters; comparing matrices
    // would pass on a transpose that happens to look right.
    for ([_]Vec2{ .init(0, 0), .init(5, 7), .init(-3, 100) }) |p| {
        try std.testing.expect(back.xform(t.xform(p)).approxEql(p, 1e-3));
    }
    try std.testing.expect(t.mul(back).approxEql(.identity, 1e-4));
}

test "a degenerate basis inverts to identity rather than NaN" {
    // A zero scale is a value someone can type into the inspector.
    const flat: Affine2D = .fromTRS(.init(3, 4), 0.5, .init(0, 1));
    const back = flat.inverse();
    try std.testing.expect(back.approxEql(.identity, 1e-6));
    try std.testing.expect(!std.math.isNan(back.origin.x));
}

test "rotation reads back the angle a transform was built with" {
    for ([_]f32{ 0, 0.5, -1.2, 3.0 }) |angle| {
        const t: Affine2D = .fromTRS(.init(1, 2), angle, .init(3, 3));
        try std.testing.expectApproxEqAbs(angle, t.rotation(), 1e-5);
    }
}

test "perspective puts the near plane at 0 and the far plane at 1" {
    const p: Mat4 = .perspective(std.math.pi / 3.0, 16.0 / 9.0, 0.1, 100);

    // Depth is zero-to-one because that is what Vulkan, Metal and D3D use.
    // Getting this wrong gives a scene that renders but sorts backwards.
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.project(.init(0, 0, -0.1)).z, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), p.project(.init(0, 0, -100)).z, 1e-3);

    // Looking down -z, so the centre of the view lands at the origin of NDC.
    const centre = p.project(.init(0, 0, -10));
    try std.testing.expectApproxEqAbs(@as(f32, 0), centre.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), centre.y, 1e-5);
}

test "perspective makes distant things smaller" {
    const p: Mat4 = .perspective(std.math.pi / 3.0, 1, 0.1, 100);

    const near = p.project(.init(1, 0, -2));
    const far = p.project(.init(1, 0, -20));
    try std.testing.expect(@abs(far.x) < @abs(near.x));
    // And both are on the same side, or the projection has flipped.
    try std.testing.expect(near.x > 0 and far.x > 0);
}

test "lookAt puts the target in front of the camera" {
    const view: Mat4 = .lookAt(.init(0, 0, 10), .zero, .init(0, 1, 0));

    // Right-handed: the camera looks down its own -z, so a point it is
    // looking at has negative z in view space. A sign error here renders the
    // scene inside out.
    const target = view.mulVec4(.{ .x = 0, .y = 0, .z = 0, .w = 1 });
    try std.testing.expectApproxEqAbs(@as(f32, -10), target.z, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), target.x, 1e-4);

    // Something behind the camera stays behind it.
    const behind = view.mulVec4(.{ .x = 0, .y = 0, .z = 20, .w = 1 });
    try std.testing.expect(behind.z > 0);
}

test "lookAt keeps up pointing up" {
    const view: Mat4 = .lookAt(.init(0, 0, 10), .zero, .init(0, 1, 0));
    const above = view.mulVec4(.{ .x = 0, .y = 5, .z = 0, .w = 1 });
    try std.testing.expect(above.y > 0);

    // From a rotated vantage point too, which is where a hand-built view
    // matrix usually goes wrong.
    const tilted: Mat4 = .lookAt(.init(7, 4, 7), .zero, .init(0, 1, 0));
    const up_point = tilted.mulVec4(.{ .x = 0, .y = 5, .z = 0, .w = 1 });
    try std.testing.expect(up_point.y > 0);
}

test "a view-projection round trip lands a point where it should" {
    const view: Mat4 = .lookAt(.init(0, 0, 5), .zero, .init(0, 1, 0));
    const proj: Mat4 = .perspective(std.math.pi / 2.0, 1, 0.1, 100);
    const vp = proj.mul(view);

    // At 90 degrees and distance 5, a point 5 up is exactly at the top edge.
    const edge = vp.project(.init(0, 5, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), edge.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), vp.project(.zero).y, 1e-5);
}

test "the model matrix agrees with the affine it came from" {
    const t: Affine3D = .fromTRS(.init(1, 2, 3), .identity, .init(2, 2, 2));
    const m: Mat4 = .fromAffine(t);

    // Two ways of saying the same thing; if they disagree, a mesh renders
    // somewhere other than where physics and the editor think it is.
    for ([_]Vec3{ .init(0, 0, 0), .init(1, 0, 0), .init(-3, 4, 5) }) |p| {
        try std.testing.expect(m.project(p).approxEql(t.xform(p), 1e-4));
    }
}

test "normals survive a non-uniform scale" {
    // A box squashed flat: the surface normal must stay perpendicular to the
    // surface, which the model matrix alone does not manage.
    const t: Affine3D = .fromTRS(.zero, .identity, .init(1, 0.1, 1));
    const n = Mat4.normalBasis(t);

    const up = n.mulVec(.init(0, 1, 0)).normalized();
    try std.testing.expect(up.approxEql(.init(0, 1, 0), 1e-4));

    // A normal along a stretched axis stays put too.
    const side = n.mulVec(.init(1, 0, 0)).normalized();
    try std.testing.expect(side.approxEql(.init(1, 0, 0), 1e-4));
}

test "a degenerate basis gives identity normals rather than NaN" {
    const flat: Affine3D = .fromTRS(.zero, .identity, .init(0, 1, 1));
    const n = Mat4.normalBasis(flat);
    try std.testing.expect(!std.math.isNan(n.c0.x));
}

test "a rect knows its own corners and centre" {
    const r: Rect = .init(10, 20, 100, 50);
    try std.testing.expect(r.max().approxEql(.init(110, 70), 1e-5));
    try std.testing.expect(r.center().approxEql(.init(60, 45), 1e-5));

    // Top-left, top-right, bottom-right, bottom-left: the order a Quad wants.
    const c = r.corners();
    try std.testing.expect(c[0].approxEql(.init(10, 20), 1e-5));
    try std.testing.expect(c[1].approxEql(.init(110, 20), 1e-5));
    try std.testing.expect(c[2].approxEql(.init(110, 70), 1e-5));
    try std.testing.expect(c[3].approxEql(.init(10, 70), 1e-5));
}

test "a rect never has a negative size" {
    // Both constructors are fed a far corner behind the near one, which is
    // what an over-inset UI rectangle produces.
    try std.testing.expect(Rect.init(0, 0, -30, -5).size.approxEql(.zero, 1e-5));

    const flipped: Rect = .fromCorners(.init(80, 60), .init(20, 10));
    try std.testing.expect(flipped.approxEql(.init(20, 10, 60, 50), 1e-5));
}

test "contains counts the border as inside" {
    const r: Rect = .init(0, 0, 10, 10);
    try std.testing.expect(r.contains(.init(5, 5)));
    // Clicking a border is not a miss, which matches the quad hit test.
    try std.testing.expect(r.contains(.init(0, 0)));
    try std.testing.expect(r.contains(.init(10, 10)));
    try std.testing.expect(!r.contains(.init(10.5, 5)));
    try std.testing.expect(!r.contains(.init(5, -0.5)));
}

test "inset shrinks a rect on all four sides" {
    const r: Rect = .init(10, 20, 200, 100);
    try std.testing.expect(r.inset(.init(16, 8)).approxEql(.init(26, 28, 168, 84), 1e-5));

    // A negative component grows it, and padding larger than the rect
    // collapses rather than inverting.
    try std.testing.expect(r.inset(.init(-5, 0)).approxEql(.init(5, 20, 210, 100), 1e-5));
    try std.testing.expect(r.inset(.init(500, 500)).size.approxEql(.zero, 1e-5));
}
