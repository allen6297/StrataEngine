//! Asset identity.
//!
//! Placeholder until the import pipeline lands: for now this is only the ID
//! type that scene files reference, so the format and the registry have
//! something concrete to round-trip. The `.import` sidecars that mint these
//! come later.

const std = @import("std");

/// A stable asset ID, written in scene files as `asset("a3f9e2c1")`.
///
/// Scenes reference assets by ID rather than by path so files can be moved and
/// renamed without breaking anything that points at them.
pub const AssetId = enum(u64) {
    none = 0,
    _,

    pub fn parse(text: []const u8) error{InvalidAssetId}!AssetId {
        if (text.len == 0 or text.len > 16) return error.InvalidAssetId;
        const raw = std.fmt.parseUnsigned(u64, text, 16) catch return error.InvalidAssetId;
        return @enumFromInt(raw);
    }

    /// Lower-case hex, no padding, so IDs read the same everywhere they appear.
    pub fn format(id: AssetId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{x}", .{@intFromEnum(id)});
    }
};

test "asset ids round-trip through hex" {
    const testing = std.testing;
    var buf: [32]u8 = undefined;

    for ([_][]const u8{ "0", "a3f9e2c1", "ffffffffffffffff", "1" }) |text| {
        const id = try AssetId.parse(text);
        const printed = try std.fmt.bufPrint(&buf, "{f}", .{id});
        try testing.expectEqualStrings(text, printed);
    }
}

test "malformed asset ids are rejected" {
    const testing = std.testing;
    for ([_][]const u8{ "", "xyz", "12345678901234567", "-1", "0x5" }) |text| {
        try testing.expectError(error.InvalidAssetId, AssetId.parse(text));
    }
}
