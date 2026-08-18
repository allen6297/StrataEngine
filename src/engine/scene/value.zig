//! The property value model shared by the scene format and the registry.
//!
//! A `Value` is what a property line carries after parsing and before it is
//! written into a component field. It stays deliberately close to the file
//! syntax — the registry, not this type, knows that `(0, 32)` belongs in a
//! `Vec2`.
//!
//! Everything here is inline except strings, which borrow from the owning
//! document's arena. That keeps reading a field back out of a component
//! allocation-free, which the saver depends on.

const std = @import("std");

const assets = @import("../assets.zig");

/// Up to four numbers in parentheses. Arity is what distinguishes a `Vec2`
/// from a `Vec3` from a `Quat` at the syntax level.
pub const Tuple = struct {
    items: [4]f64 = @splat(0),
    len: u8 = 0,

    pub fn init(values: []const f64) Tuple {
        std.debug.assert(values.len <= 4);
        var t: Tuple = .{ .len = @intCast(values.len) };
        @memcpy(t.items[0..values.len], values);
        return t;
    }

    pub fn slice(t: *const Tuple) []const f64 {
        return t.items[0..t.len];
    }
};

pub const Value = union(enum) {
    bool: bool,
    /// Whole numbers stay integral until the registry decides the field type,
    /// so `scale = (1, 1)` can fill a float field without a lossy detour.
    int: i64,
    float: f64,
    /// Borrowed. Parsed values point into the owning document's arena.
    string: []const u8,
    tuple: Tuple,
    asset: assets.AssetId,
    /// An unresolved `path("../Player")`. The loader's reference pass turns
    /// these into entity handles once every node in the scene exists; an
    /// `Entity` is deliberately not representable here, because a handle has
    /// no meaning in a file.
    path: []const u8,

    pub fn tuple2(x: f64, y: f64) Value {
        return .{ .tuple = .init(&.{ x, y }) };
    }

    pub fn tuple3(x: f64, y: f64, z: f64) Value {
        return .{ .tuple = .init(&.{ x, y, z }) };
    }

    pub fn tuple4(x: f64, y: f64, z: f64, w: f64) Value {
        return .{ .tuple = .init(&.{ x, y, z, w }) };
    }

    /// Whether two values would be written identically.
    ///
    /// Numeric kinds compare across `int` and `float`, because the parser
    /// leaves whole numbers integral until a field type decides — `1` and
    /// `1.0` are the same value in a scene file and have to compare equal, or
    /// the override diff would write out fields that did not change.
    pub fn eql(a: Value, b: Value) bool {
        switch (a) {
            .int, .float => switch (b) {
                .int, .float => return a.asFloat() == b.asFloat(),
                else => return false,
            },
            else => {},
        }
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .bool => a.bool == b.bool,
            .string => std.mem.eql(u8, a.string, b.string),
            .path => std.mem.eql(u8, a.path, b.path),
            .asset => a.asset == b.asset,
            .tuple => std.mem.eql(f64, a.tuple.slice(), b.tuple.slice()),
            .int, .float => unreachable,
        };
    }

    fn asFloat(v: Value) f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => unreachable,
        };
    }

    pub fn format(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (v) {
            .bool => |b| try w.writeAll(if (b) "true" else "false"),
            .int => |i| try w.print("{d}", .{i}),
            .float => |f| try writeFloat(w, f),
            .string => |s| try writeQuoted(w, s),
            .tuple => |t| {
                try w.writeByte('(');
                for (t.slice(), 0..) |component, i| {
                    if (i != 0) try w.writeAll(", ");
                    try writeFloat(w, component);
                }
                try w.writeByte(')');
            },
            .asset => |id| {
                try w.writeAll("asset(\"");
                try id.format(w);
                try w.writeAll("\")");
            },
            .path => |p| {
                try w.writeAll("path(");
                try writeQuoted(w, p);
                try w.writeByte(')');
            },
        }
    }
};

/// Shortest representation that reads back identically, so saving a scene
/// twice produces the same bytes and diffs stay small.
///
/// Most engine fields are `f32`, and widening one to `f64` to travel as a
/// `Value` turns `0.7071068` into `0.7071068286895752`. So: if the number
/// survives a round trip through `f32`, print it at `f32` precision. That is
/// lossless — the shorter text parses back to the same `f32`, and therefore to
/// the same `f64` — and it keeps quaternions and scales readable.
pub fn writeFloat(w: *std.Io.Writer, f: f64) std.Io.Writer.Error!void {
    if (f == @trunc(f) and @abs(f) < 1e15) {
        try w.print("{d}", .{@as(i64, @intFromFloat(f))});
        return;
    }
    const narrowed: f32 = @floatCast(f);
    if (@as(f64, narrowed) == f) {
        try w.print("{d}", .{narrowed});
    } else {
        try w.print("{d}", .{f});
    }
}

pub fn writeQuoted(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

const testing = std.testing;

fn expectFormat(expected: []const u8, v: Value) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try v.format(&w);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "values format back to their file syntax" {
    try expectFormat("true", .{ .bool = true });
    try expectFormat("false", .{ .bool = false });
    try expectFormat("-12", .{ .int = -12 });
    try expectFormat("(0, 32)", .tuple2(0, 32));
    try expectFormat("(1, 2, 3)", .tuple3(1, 2, 3));
    try expectFormat("(0, 0, 0, 1)", .tuple4(0, 0, 0, 1));
    try expectFormat("\"hi\"", .{ .string = "hi" });
    try expectFormat("asset(\"a3f9e2c1\")", .{ .asset = try assets.AssetId.parse("a3f9e2c1") });
    try expectFormat("path(\"../Player\")", .{ .path = "../Player" });
}

test "whole floats lose their trailing zeros" {
    try expectFormat("32", .{ .float = 32.0 });
    try expectFormat("-4", .{ .float = -4.0 });
    try expectFormat("0.5", .{ .float = 0.5 });
    try expectFormat("(0.25, 8)", .tuple2(0.25, 8.0));
}

test "f32-representable values print at f32 precision" {
    // What a Quat.x of 0.7071068 becomes after widening to f64 for transport.
    const widened: f64 = @as(f32, 0.7071068);
    try expectFormat("0.7071068", .{ .float = widened });
    try expectFormat("(0, 0.7071068, 0, 0.7071068)", .tuple4(0, widened, 0, widened));

    // A genuine f64 that no f32 can hold keeps its full precision.
    try expectFormat("0.1", .{ .float = 0.1 });
    try expectFormat("0.000012345678901234568", .{ .float = 1.2345678901234567e-5 });
}

test "strings escape what would break the line" {
    try expectFormat("\"a\\\"b\"", .{ .string = "a\"b" });
    try expectFormat("\"a\\\\b\"", .{ .string = "a\\b" });
    try expectFormat("\"a\\nb\"", .{ .string = "a\nb" });
}

test "values compare by what they would be written as" {
    try std.testing.expect(Value.eql(.{ .bool = true }, .{ .bool = true }));
    try std.testing.expect(!Value.eql(.{ .bool = true }, .{ .bool = false }));

    // A whole number may arrive as either kind depending on how it was
    // written, and they mean the same thing.
    try std.testing.expect(Value.eql(.{ .int = 1 }, .{ .float = 1.0 }));
    try std.testing.expect(!Value.eql(.{ .int = 1 }, .{ .float = 1.5 }));

    try std.testing.expect(Value.eql(.tuple2(1, 2), .tuple2(1, 2)));
    try std.testing.expect(!Value.eql(.tuple2(1, 2), .tuple2(1, 3)));
    // Different arity is different, not a prefix match.
    try std.testing.expect(!Value.eql(.tuple2(1, 2), .tuple3(1, 2, 0)));

    try std.testing.expect(Value.eql(.{ .string = "a" }, .{ .string = "a" }));
    try std.testing.expect(!Value.eql(.{ .string = "a" }, .{ .path = "a" }));
}
