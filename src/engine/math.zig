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
