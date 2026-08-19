//! Tile maps: a grid of pictures from one sheet, as a single node.
//!
//! A level is hundreds or thousands of tiles. As nodes that would be thousands
//! of entities, thousands of physics bodies, and a scene file nobody can open
//! — so a tile map is one node holding a grid, and the grid is a property.
//!
//! The scene format is line-based, so the grid travels as one string. It is
//! run-length encoded because a level is mostly runs: empty sky, a floor, a
//! wall. `12x0` is twelve empties, `3` is one solid, and a row of a hundred
//! identical tiles costs five characters rather than two hundred. That keeps
//! the file both small and legible, which a base64 blob would not.
//!
//! Collision is generated per horizontal run rather than per tile. A floor a
//! hundred tiles wide is one box, not a hundred, and the solver never sees the
//! difference — except in the contact count, where it sees it very much.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("assets.zig");
const math = @import("math.zig");

const AssetId = assets.AssetId;
const Vec2 = math.Vec2;
const Color = math.Color;
const Bounds = @import("render.zig").Bounds;

/// The index meaning "nothing here".
///
/// Zero rather than a sentinel, so an empty map is an empty string and a
/// hand-written row of zeroes reads as blank. Tile 0 of a sheet is therefore
/// unusable, which costs one cell out of however many and saves every scene
/// file from carrying a special value.
pub const empty_tile: u16 = 0;

pub const TileMap = struct {
    pub const component_name = "tilemap";
    /// Decoded on demand from `tiles` and rebuilt whenever that changes, so
    /// writing it to a scene would duplicate the string it came from.
    pub const skip_fields = .{ "cells", "decoded_from" };

    /// The sheet. Tile 1 is its top-left cell, read left to right, top to
    /// bottom — the same order `AnimatedSprite2D` reads a strip in.
    texture: AssetId = .none,
    /// Cells across the sheet. Rows are however many fit.
    columns: u16 = 1,
    /// Size of one cell on screen, in scene units. Independent of the sheet's
    /// pixel size so a 16px tileset can draw at 32 units without resampling
    /// the source.
    tile_size: Vec2 = .init(32, 32),

    /// Grid dimensions, in tiles.
    width: u16 = 0,
    height: u16 = 0,
    /// Run-length encoded row-major indices: `COUNTxVALUE` or a bare `VALUE`
    /// for one, separated by commas.
    tiles: []const u8 = "",
    /// Which indices collide, comma separated. Empty means the map is
    /// scenery — a background layer is the common case and should not have to
    /// say it has no collision.
    solid: []const u8 = "",
    /// Multiplied with the sheet.
    color: Color = .{},

    /// Decoded grid, owned by whoever called `decode`.
    cells: []u16 = &.{},
    /// The string `cells` was built from. Compared by pointer and length
    /// rather than content: the scene arena owns these and they do not move,
    /// so a changed pointer means a changed map and comparing bytes every
    /// frame would cost more than the decode it guards.
    decoded_from: []const u8 = "",

    pub fn cellCount(self: TileMap) usize {
        return @as(usize, self.width) * self.height;
    }

    /// The tile at a cell, or `empty_tile` outside the grid.
    pub fn at(self: TileMap, x: i32, y: i32) u16 {
        if (x < 0 or y < 0) return empty_tile;
        if (x >= self.width or y >= self.height) return empty_tile;
        const index = @as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x));
        if (index >= self.cells.len) return empty_tile;
        return self.cells[index];
    }

    /// Whether an index is listed in `solid`.
    ///
    /// Parsed on each ask rather than kept as a set: the list is a handful of
    /// numbers, it is consulted once per run during collision build and never
    /// during a frame, and a set would be another thing to keep in step with
    /// the string.
    pub fn isSolid(self: TileMap, tile: u16) bool {
        if (tile == empty_tile) return false;
        var it = std.mem.tokenizeAny(u8, self.solid, ", ");
        while (it.next()) |field| {
            const value = std.fmt.parseInt(u16, field, 10) catch continue;
            if (value == tile) return true;
        }
        return false;
    }

    /// Where a tile sits on the sheet, in 0..1.
    pub fn uv(self: TileMap, tile: u16) Bounds {
        const columns: f32 = @floatFromInt(@max(self.columns, 1));
        // Tile 1 is cell 0, because 0 means empty.
        const cell = tile - 1;
        const column: f32 = @floatFromInt(cell % @max(self.columns, 1));
        const row: f32 = @floatFromInt(cell / @max(self.columns, 1));

        // The sheet's row count is implied by its height, which the draw list
        // does not know — so rows are addressed in the same units as columns
        // and the caller scales by the sheet's aspect. Square cells are the
        // overwhelmingly common case and this keeps the component to one
        // number instead of two that must agree.
        return .{
            .min = .init(column / columns, row / columns),
            .max = .init((column + 1) / columns, (row + 1) / columns),
        };
    }

    /// The rectangle a cell covers, relative to the map's origin.
    pub fn cellRect(self: TileMap, x: i32, y: i32) Bounds {
        const min: Vec2 = .init(
            @as(f32, @floatFromInt(x)) * self.tile_size.x,
            @as(f32, @floatFromInt(y)) * self.tile_size.y,
        );
        return .{ .min = min, .max = min.add(self.tile_size) };
    }
};

pub const DecodeError = error{
    /// A field that is not a number, or a run of zero.
    Malformed,
    /// More tiles than `width * height` describes.
    TooManyTiles,
} || Allocator.Error;

/// Expands `map.tiles` into `map.cells`, reusing the buffer when it can.
///
/// Idempotent: a map whose string has not changed is left alone, which is what
/// makes it safe to call every frame.
pub fn decode(gpa: Allocator, map: *TileMap) DecodeError!void {
    if (map.cells.len == map.cellCount() and
        map.decoded_from.ptr == map.tiles.ptr and
        map.decoded_from.len == map.tiles.len) return;

    const count = map.cellCount();
    if (map.cells.len != count) {
        gpa.free(map.cells);
        map.cells = try gpa.alloc(u16, count);
    }
    @memset(map.cells, empty_tile);
    map.decoded_from = map.tiles;

    var written: usize = 0;
    var it = std.mem.tokenizeAny(u8, map.tiles, ", \t");
    while (it.next()) |field| {
        var run: usize = 1;
        var value_text = field;

        if (std.mem.indexOfScalar(u8, field, 'x')) |split| {
            run = std.fmt.parseInt(usize, field[0..split], 10) catch return error.Malformed;
            if (run == 0) return error.Malformed;
            value_text = field[split + 1 ..];
        }

        const value = std.fmt.parseInt(u16, value_text, 10) catch return error.Malformed;
        if (written + run > count) return error.TooManyTiles;

        @memset(map.cells[written .. written + run], value);
        written += run;
    }
}

pub fn free(gpa: Allocator, map: *TileMap) void {
    gpa.free(map.cells);
    map.cells = &.{};
    map.decoded_from = "";
}

/// A run of solid tiles along one row, as a rectangle in map space.
pub const Run = struct {
    /// In tiles.
    x: u16,
    y: u16,
    length: u16,
};

/// Every horizontal run of solid tiles.
///
/// Rows rather than a full rectangle merge: merging vertically too would
/// halve the box count again on a big open floor and needs a second pass with
/// bookkeeping, and a row merge already turns a hundred-tile floor into one
/// box. Worth revisiting when a profile says so.
pub fn solidRuns(gpa: Allocator, map: TileMap, out: *std.ArrayList(Run)) Allocator.Error!void {
    out.clearRetainingCapacity();

    var y: u16 = 0;
    while (y < map.height) : (y += 1) {
        var x: u16 = 0;
        while (x < map.width) {
            if (!map.isSolid(map.at(x, y))) {
                x += 1;
                continue;
            }
            const start = x;
            while (x < map.width and map.isSolid(map.at(x, y))) : (x += 1) {}
            try out.append(gpa, .{ .x = start, .y = y, .length = x - start });
        }
    }
}

const testing = std.testing;

test "a run-length string expands to a grid" {
    const gpa = testing.allocator;
    // "2x2" is two tiles of value two; a bare "2" would be one.
    var map: TileMap = .{ .width = 4, .height = 2, .tiles = "4x0,2x1,2x2" };
    defer free(gpa, &map);

    try decode(gpa, &map);
    try testing.expectEqual(@as(usize, 8), map.cells.len);

    // First row empty, second two ones then two twos.
    try testing.expectEqual(@as(u16, 0), map.at(0, 0));
    try testing.expectEqual(@as(u16, 1), map.at(0, 1));
    try testing.expectEqual(@as(u16, 1), map.at(1, 1));
    try testing.expectEqual(@as(u16, 2), map.at(2, 1));
    try testing.expectEqual(@as(u16, 2), map.at(3, 1));
}

test "a bare number is a run of one" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 3, .height = 1, .tiles = "1,2,3" };
    defer free(gpa, &map);

    try decode(gpa, &map);
    try testing.expectEqual(@as(u16, 1), map.at(0, 0));
    try testing.expectEqual(@as(u16, 2), map.at(1, 0));
    try testing.expectEqual(@as(u16, 3), map.at(2, 0));
}

test "a short string leaves the rest empty" {
    const gpa = testing.allocator;
    // Under-filling is what a hand-written map looks like while it is being
    // written, and it should draw what is there rather than refusing.
    var map: TileMap = .{ .width = 4, .height = 2, .tiles = "2x5" };
    defer free(gpa, &map);

    try decode(gpa, &map);
    try testing.expectEqual(@as(u16, 5), map.at(0, 0));
    try testing.expectEqual(@as(u16, 0), map.at(2, 0));
    try testing.expectEqual(@as(u16, 0), map.at(3, 1));
}

test "malformed input is reported rather than guessed at" {
    const gpa = testing.allocator;

    var bad: TileMap = .{ .width = 2, .height = 1, .tiles = "1,banana" };
    defer free(gpa, &bad);
    try testing.expectError(error.Malformed, decode(gpa, &bad));

    // A run of zero would consume nothing and loop forever if it were allowed
    // to mean anything.
    var zero: TileMap = .{ .width = 2, .height = 1, .tiles = "0x3" };
    defer free(gpa, &zero);
    try testing.expectError(error.Malformed, decode(gpa, &zero));

    var over: TileMap = .{ .width = 2, .height = 1, .tiles = "9x1" };
    defer free(gpa, &over);
    try testing.expectError(error.TooManyTiles, decode(gpa, &over));
}

test "decoding twice does not redo the work" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 2, .height = 2, .tiles = "4x7" };
    defer free(gpa, &map);

    try decode(gpa, &map);
    const first = map.cells.ptr;

    // Called every frame, so an unchanged map must not reallocate. The buffer
    // staying put is the observable form of that.
    try decode(gpa, &map);
    try testing.expectEqual(first, map.cells.ptr);
}

test "changing the string rebuilds the grid" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 2, .height = 1, .tiles = "2x1" };
    defer free(gpa, &map);

    try decode(gpa, &map);
    try testing.expectEqual(@as(u16, 1), map.at(0, 0));

    map.tiles = "2x4";
    try decode(gpa, &map);
    try testing.expectEqual(@as(u16, 4), map.at(0, 0));
}

test "out-of-bounds cells read as empty rather than trapping" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 2, .height = 2, .tiles = "4x1" };
    defer free(gpa, &map);
    try decode(gpa, &map);

    // Culling and collision both walk past the edges by design.
    try testing.expectEqual(empty_tile, map.at(-1, 0));
    try testing.expectEqual(empty_tile, map.at(0, -1));
    try testing.expectEqual(empty_tile, map.at(2, 0));
    try testing.expectEqual(empty_tile, map.at(0, 99));
}

test "solid lists which indices collide" {
    var map: TileMap = .{ .solid = "1,3" };
    try testing.expect(map.isSolid(1));
    try testing.expect(!map.isSolid(2));
    try testing.expect(map.isSolid(3));
    // Empty is never solid, whatever the list says.
    try testing.expect(!map.isSolid(empty_tile));

    // A scenery layer says nothing and collides with nothing.
    const scenery: TileMap = .{};
    try testing.expect(!scenery.isSolid(1));
}

test "solid tiles merge into horizontal runs" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 6, .height = 2, .tiles = "6x1,2x0,2x1,2x0", .solid = "1" };
    defer free(gpa, &map);
    try decode(gpa, &map);

    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    try solidRuns(gpa, map, &runs);

    // A floor of six becomes one box, not six. That ratio is the whole point.
    try testing.expectEqual(@as(usize, 2), runs.items.len);
    try testing.expectEqual(@as(u16, 6), runs.items[0].length);
    try testing.expectEqual(@as(u16, 0), runs.items[0].y);
    try testing.expectEqual(@as(u16, 2), runs.items[1].x);
    try testing.expectEqual(@as(u16, 2), runs.items[1].length);
}

test "runs stop at row ends rather than wrapping" {
    const gpa = testing.allocator;
    // Solid all the way across two rows. Wrapping would make one run of six
    // and put collision through the middle of the level.
    var map: TileMap = .{ .width = 3, .height = 2, .tiles = "6x1", .solid = "1" };
    defer free(gpa, &map);
    try decode(gpa, &map);

    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    try solidRuns(gpa, map, &runs);

    try testing.expectEqual(@as(usize, 2), runs.items.len);
    try testing.expectEqual(@as(u16, 3), runs.items[0].length);
    try testing.expectEqual(@as(u16, 3), runs.items[1].length);
    try testing.expectEqual(@as(u16, 1), runs.items[1].y);
}

test "a map with no solid tiles produces no bodies" {
    const gpa = testing.allocator;
    var map: TileMap = .{ .width = 4, .height = 4, .tiles = "16x2", .solid = "1" };
    defer free(gpa, &map);
    try decode(gpa, &map);

    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    try solidRuns(gpa, map, &runs);
    try testing.expectEqual(@as(usize, 0), runs.items.len);
}

test "tile UVs address the sheet from one" {
    const map: TileMap = .{ .columns = 4 };

    // Tile 1 is the top-left cell: zero means empty, so the sheet is
    // one-based and the arithmetic has to account for it.
    const first = map.uv(1);
    try testing.expectApproxEqAbs(@as(f32, 0), first.min.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), first.max.x, 1e-6);

    const fifth = map.uv(5);
    try testing.expectApproxEqAbs(@as(f32, 0), fifth.min.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), fifth.min.y, 1e-6);
}

test "a cell's rectangle follows the tile size" {
    const map: TileMap = .{ .tile_size = .init(16, 24) };
    const r = map.cellRect(2, 3);
    try testing.expectEqual(@as(f32, 32), r.min.x);
    try testing.expectEqual(@as(f32, 72), r.min.y);
    try testing.expectEqual(@as(f32, 48), r.max.x);
    try testing.expectEqual(@as(f32, 96), r.max.y);
}
