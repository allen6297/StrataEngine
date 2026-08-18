//! Vertex data for the built-in primitives.
//!
//! Generated at comptime rather than loaded, so a clone builds with no asset
//! files and the numbers are visible in the source. All three fit inside the
//! unit cube centred on the origin, which is what lets the frustum test in
//! `render3d.zig` use one bound for every primitive.

const std = @import("std");

const math = @import("../math.zig");
const Vec3 = math.Vec3;

pub const Vertex = extern struct {
    position: [3]f32,
    /// Unit length in model space. The shader transforms it by the normal
    /// basis, which is where non-uniform scale is accounted for.
    normal: [3]f32,
};

pub const Mesh = struct {
    vertices: []const Vertex,
    indices: []const u16,
};

/// A cube with flat faces.
///
/// Twenty-four vertices rather than eight: a cube corner belongs to three
/// faces with three different normals, and sharing the vertex would average
/// them into a rounded-looking corner.
pub const box: Mesh = .{ .vertices = &box_vertices, .indices = &box_indices };
pub const plane: Mesh = .{ .vertices = &plane_vertices, .indices = &plane_indices };
pub const sphere: Mesh = .{ .vertices = &sphere_vertices, .indices = &sphere_indices };

const box_faces = [6]struct { normal: Vec3, u: Vec3, v: Vec3 }{
    .{ .normal = .init(0, 0, 1), .u = .init(1, 0, 0), .v = .init(0, 1, 0) },
    .{ .normal = .init(0, 0, -1), .u = .init(-1, 0, 0), .v = .init(0, 1, 0) },
    .{ .normal = .init(1, 0, 0), .u = .init(0, 0, -1), .v = .init(0, 1, 0) },
    .{ .normal = .init(-1, 0, 0), .u = .init(0, 0, 1), .v = .init(0, 1, 0) },
    .{ .normal = .init(0, 1, 0), .u = .init(1, 0, 0), .v = .init(0, 0, -1) },
    .{ .normal = .init(0, -1, 0), .u = .init(1, 0, 0), .v = .init(0, 0, 1) },
};

const box_vertices = blk: {
    var out: [24]Vertex = undefined;
    for (box_faces, 0..) |face, f| {
        const centre = face.normal.scaled(0.5);
        const corners = [4]Vec3{
            centre.add(face.u.scaled(-0.5)).add(face.v.scaled(-0.5)),
            centre.add(face.u.scaled(0.5)).add(face.v.scaled(-0.5)),
            centre.add(face.u.scaled(0.5)).add(face.v.scaled(0.5)),
            centre.add(face.u.scaled(-0.5)).add(face.v.scaled(0.5)),
        };
        for (corners, 0..) |corner, i| {
            out[f * 4 + i] = .{
                .position = .{ corner.x, corner.y, corner.z },
                .normal = .{ face.normal.x, face.normal.y, face.normal.z },
            };
        }
    }
    break :blk out;
};

const box_indices = blk: {
    var out: [36]u16 = undefined;
    for (0..6) |f| {
        const base: u16 = @intCast(f * 4);
        // Counter-clockwise when seen from outside, which is what the
        // pipeline's back-face culling expects.
        const face = [6]u16{ base, base + 1, base + 2, base, base + 2, base + 3 };
        @memcpy(out[f * 6 ..][0..6], &face);
    }
    break :blk out;
};

const plane_vertices = [4]Vertex{
    .{ .position = .{ -0.5, 0, -0.5 }, .normal = .{ 0, 1, 0 } },
    .{ .position = .{ -0.5, 0, 0.5 }, .normal = .{ 0, 1, 0 } },
    .{ .position = .{ 0.5, 0, 0.5 }, .normal = .{ 0, 1, 0 } },
    .{ .position = .{ 0.5, 0, -0.5 }, .normal = .{ 0, 1, 0 } },
};

const plane_indices = [6]u16{ 0, 1, 2, 0, 2, 3 };

/// Rings of latitude by segments of longitude. Coarse enough to stay small in
/// the binary, fine enough that a lit sphere reads as round.
const sphere_rings = 12;
const sphere_segments = 18;

const sphere_vertices = blk: {
    @setEvalBranchQuota(20_000);
    var out: [(sphere_rings + 1) * (sphere_segments + 1)]Vertex = undefined;
    var i: usize = 0;
    for (0..sphere_rings + 1) |ring| {
        const phi = std.math.pi * @as(f32, @floatFromInt(ring)) / sphere_rings;
        for (0..sphere_segments + 1) |seg| {
            const theta = 2 * std.math.pi * @as(f32, @floatFromInt(seg)) / sphere_segments;
            // Unit diameter, so it fits the same bound as the box.
            const n: Vec3 = .init(
                @sin(phi) * @cos(theta),
                @cos(phi),
                @sin(phi) * @sin(theta),
            );
            out[i] = .{
                .position = .{ n.x * 0.5, n.y * 0.5, n.z * 0.5 },
                .normal = .{ n.x, n.y, n.z },
            };
            i += 1;
        }
    }
    break :blk out;
};

const sphere_indices = blk: {
    @setEvalBranchQuota(20_000);
    var out: [sphere_rings * sphere_segments * 6]u16 = undefined;
    var i: usize = 0;
    for (0..sphere_rings) |ring| {
        for (0..sphere_segments) |seg| {
            const a: u16 = @intCast(ring * (sphere_segments + 1) + seg);
            const b: u16 = @intCast(a + sphere_segments + 1);
            // Wound counter-clockwise seen from outside. The obvious ordering
            // (a, b, a+1) is inside-out, which renders as a dark sphere
            // because every visible face is a back face.
            const quad = [6]u16{ a, a + 1, b, a + 1, b + 1, b };
            @memcpy(out[i..][0..6], &quad);
            i += 6;
        }
    }
    break :blk out;
};

const testing = std.testing;

test "every primitive fits inside the unit cube" {
    // The frustum test uses one bound for all three, so a primitive poking
    // outside it would be culled while still on screen.
    for ([_]Mesh{ box, plane, sphere }) |m| {
        for (m.vertices) |v| {
            for (v.position) |coord| {
                try testing.expect(@abs(coord) <= 0.5 + 1e-5);
            }
        }
    }
}

test "normals are unit length" {
    // Lighting scales with normal length, so a mesh with long normals is
    // simply brighter — which reads as a shader bug rather than a data one.
    for ([_]Mesh{ box, plane, sphere }) |m| {
        for (m.vertices) |v| {
            const n: Vec3 = .init(v.normal[0], v.normal[1], v.normal[2]);
            try testing.expectApproxEqAbs(@as(f32, 1), n.length(), 1e-4);
        }
    }
}

test "indices stay inside the vertex array" {
    for ([_]Mesh{ box, plane, sphere }) |m| {
        try testing.expect(m.indices.len % 3 == 0);
        for (m.indices) |index| {
            try testing.expect(index < m.vertices.len);
        }
    }
}

test "the box has six distinct face normals" {
    // Shared corners would average the normals and round the cube off.
    var seen: [6]Vec3 = undefined;
    var count: usize = 0;
    for (box.vertices) |v| {
        const n: Vec3 = .init(v.normal[0], v.normal[1], v.normal[2]);
        for (seen[0..count]) |s| {
            if (s.approxEql(n, 1e-5)) break;
        } else {
            seen[count] = n;
            count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 6), count);
    try testing.expectEqual(@as(usize, 24), box.vertices.len);
}

test "every primitive winds its faces outward" {
    // Back-face culling drops anything wound the wrong way, so a mistake here
    // renders a solid as its own interior — which looks like a lighting bug,
    // not a geometry one. The sphere shipped inside-out because this test
    // originally only covered the box.
    for ([_]Mesh{ box, plane, sphere }) |m| {
        var i: usize = 0;
        while (i < m.indices.len) : (i += 3) {
            const a = m.vertices[m.indices[i]];
            const b = m.vertices[m.indices[i + 1]];
            const cv = m.vertices[m.indices[i + 2]];

            const pa: Vec3 = .init(a.position[0], a.position[1], a.position[2]);
            const pb: Vec3 = .init(b.position[0], b.position[1], b.position[2]);
            const pc: Vec3 = .init(cv.position[0], cv.position[1], cv.position[2]);

            const cross = pb.sub(pa).cross(pc.sub(pa));
            // Degenerate at the sphere's poles, where a "quad" is a triangle.
            // Those draw nothing either way, so they have no winding to check.
            if (cross.length() < 1e-6) continue;

            // The triangle's own normal has to agree with the stored one.
            const stored: Vec3 = .init(a.normal[0], a.normal[1], a.normal[2]);
            try testing.expect(cross.normalized().dot(stored) > 0.85);
        }
    }
}

test "the sphere is actually spherical" {
    for (sphere.vertices) |v| {
        const p: Vec3 = .init(v.position[0], v.position[1], v.position[2]);
        try testing.expectApproxEqAbs(@as(f32, 0.5), p.length(), 1e-4);
        // On a unit sphere the normal is the direction from the centre.
        const n: Vec3 = .init(v.normal[0], v.normal[1], v.normal[2]);
        try testing.expect(p.normalized().approxEql(n, 1e-4));
    }
}
