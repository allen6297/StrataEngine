//! The pack file: everything a shipped game needs, in one blob.
//!
//! A pack holds named entries — scenes now, assets and compiled RoseGold
//! bytecode later. It is read whole into memory and indexed; entries are slices
//! into that buffer, so looking one up copies nothing.
//!
//! Layout, all integers little-endian and all offsets relative to the *start of
//! the pack* rather than the start of the file:
//!
//!     magic   "STRATAPK"      8 bytes
//!     version u32
//!     count   u32
//!     entries count * 16      name_offset, name_len, data_offset, data_len
//!     names   ...
//!     data    ...
//!
//! Pack-relative offsets are what let the same bytes work either as a
//! standalone `game.pck` or appended to a copy of the runtime, which is how
//! single-file export works: the last 8 bytes of the executable hold the offset
//! the pack starts at.
//!
//! Everything here treats the pack as untrusted. A corrupt or truncated file is
//! a normal thing to encounter — a half-finished download, a failed export —
//! and must produce an error rather than an out-of-bounds read.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const magic = "STRATAPK";
pub const version: u32 = 1;

/// Bytes at the end of an executable holding the pack's start offset.
pub const trailer_size = 8;

const header_size = 16;
const entry_size = 16;

pub const Error = error{
    /// No pack magic where one was expected.
    NotAPack,
    /// Magic matched but the layout does not hold together.
    CorruptPack,
    /// Written by a newer Strata than this one.
    UnsupportedVersion,
};

pub const Entry = struct {
    name: []const u8,
    data: []const u8,
};

/// A parsed pack. Owns its bytes.
pub const Pack = struct {
    gpa: Allocator,
    bytes: []const u8,
    entries: []Entry,

    /// Takes ownership of `bytes` on success; frees it on failure, so a caller
    /// never has to guess who owns what.
    pub fn parse(gpa: Allocator, bytes: []const u8) (Error || Allocator.Error)!Pack {
        errdefer gpa.free(bytes);

        if (bytes.len < header_size) return error.NotAPack;
        if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.NotAPack;

        const file_version = std.mem.readInt(u32, bytes[8..12], .little);
        if (file_version != version) return error.UnsupportedVersion;

        const entry_count = std.mem.readInt(u32, bytes[12..16], .little);
        const directory_end = header_size + @as(u64, entry_count) * entry_size;
        if (directory_end > bytes.len) return error.CorruptPack;

        const entries = try gpa.alloc(Entry, entry_count);
        errdefer gpa.free(entries);

        for (entries, 0..) |*entry, i| {
            const at = header_size + i * entry_size;
            const name_offset = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const name_len = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            const data_offset = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
            const data_len = std.mem.readInt(u32, bytes[at + 12 ..][0..4], .little);

            entry.* = .{
                .name = try slice(bytes, name_offset, name_len),
                .data = try slice(bytes, data_offset, data_len),
            };
            if (entry.name.len == 0) return error.CorruptPack;
        }

        return .{ .gpa = gpa, .bytes = bytes, .entries = entries };
    }

    pub fn deinit(self: *Pack) void {
        self.gpa.free(self.entries);
        self.gpa.free(self.bytes);
        self.* = undefined;
    }

    pub fn get(self: *const Pack, name: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.data;
        }
        return null;
    }

    pub fn count(self: *const Pack) usize {
        return self.entries.len;
    }
};

/// Checked so a bad offset is an error rather than a crash. `u64` arithmetic
/// because two `u32`s can overflow one.
fn slice(bytes: []const u8, offset: u32, len: u32) Error![]const u8 {
    const end = @as(u64, offset) + @as(u64, len);
    if (end > bytes.len) return error.CorruptPack;
    return bytes[offset..][0..len];
}

/// Collects entries, then writes them out in one pass.
///
/// Names and data are borrowed until `write` is called, so the caller keeps
/// whatever they point at alive until then.
pub const Builder = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const empty: Builder = .{};

    pub fn deinit(self: *Builder, gpa: Allocator) void {
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    pub fn add(self: *Builder, gpa: Allocator, name: []const u8, data: []const u8) Allocator.Error!void {
        try self.entries.append(gpa, .{ .name = name, .data = data });
    }

    pub fn write(self: *const Builder, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const entry_count: u32 = @intCast(self.entries.items.len);

        const names_at: u32 = @intCast(header_size + self.entries.items.len * entry_size);
        var data_at: u32 = names_at;
        for (self.entries.items) |entry| data_at += @intCast(entry.name.len);

        try w.writeAll(magic);
        try w.writeInt(u32, version, .little);
        try w.writeInt(u32, entry_count, .little);

        var name_cursor = names_at;
        var data_cursor = data_at;
        for (self.entries.items) |entry| {
            try w.writeInt(u32, name_cursor, .little);
            try w.writeInt(u32, @intCast(entry.name.len), .little);
            try w.writeInt(u32, data_cursor, .little);
            try w.writeInt(u32, @intCast(entry.data.len), .little);
            name_cursor += @intCast(entry.name.len);
            data_cursor += @intCast(entry.data.len);
        }

        for (self.entries.items) |entry| try w.writeAll(entry.name);
        for (self.entries.items) |entry| try w.writeAll(entry.data);
    }
};

pub const OpenError = Error || Allocator.Error || std.Io.Dir.ReadFileAllocError;

/// Largest pack we will read. A bound so a corrupt trailer cannot ask for an
/// unbounded allocation.
pub const max_pack_bytes = 2 * 1024 * 1024 * 1024;

/// Opens a standalone `.pck`.
pub fn openFile(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
) OpenError!Pack {
    const bytes = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_pack_bytes));
    return Pack.parse(gpa, bytes);
}

/// Opens a pack appended to `sub_path`, or returns null when there isn't one.
///
/// The trailing 8 bytes are read as the pack's start offset and then checked
/// for magic there. A plain runtime binary's last bytes are arbitrary, so that
/// check is what distinguishes "no pack appended" from "a pack is here" —
/// null means the former, an error means the latter but broken.
pub fn openAppended(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
) OpenError!?Pack {
    const whole = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_pack_bytes));
    defer gpa.free(whole);

    if (whole.len < trailer_size + header_size) return null;

    const offset = std.mem.readInt(u64, whole[whole.len - trailer_size ..][0..8], .little);
    if (offset > whole.len - trailer_size) return null;

    const region = whole[@intCast(offset) .. whole.len - trailer_size];
    if (region.len < header_size) return null;
    if (!std.mem.eql(u8, region[0..magic.len], magic)) return null;

    return try Pack.parse(gpa, try gpa.dupe(u8, region));
}

/// The entry naming the scene to boot. Export writes it; without it a pack is
/// data with no entry point.
pub const boot_entry = "boot";

/// Mounts the game's pack, or returns null when there is none.
///
/// Three places, in order: appended to this executable, `game.pck` beside it,
/// then `../Resources/game.pck`. The last is the macOS .app layout, which is
/// how a signed game ships there — appending to a Mach-O leaves it unsignable,
/// so a bundle keeps the executable's bytes untouched.
///
/// `exe_path` is the path the process was launched with; the directory
/// fallbacks use SDL's base path so they do not depend on the working
/// directory.
pub fn mount(
    gpa: Allocator,
    io: std.Io,
    exe_path: ?[]const u8,
    base_dir: ?[]const u8,
) OpenError!?Pack {
    if (exe_path) |path| {
        if (try openAppended(gpa, io, .cwd(), path)) |found| return found;
    }

    const dir = base_dir orelse return null;
    for ([_][]const []const u8{
        &.{ dir, "game.pck" },
        &.{ dir, "..", "Resources", "game.pck" },
    }) |parts| {
        const candidate = try std.fs.path.join(gpa, parts);
        defer gpa.free(candidate);

        if (openFile(gpa, io, .cwd(), candidate)) |found| {
            return found;
        } else |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        }
    }
    return null;
}

/// Writes the trailer that `openAppended` looks for.
pub fn writeTrailer(w: *std.Io.Writer, pack_offset: u64) std.Io.Writer.Error!void {
    try w.writeInt(u64, pack_offset, .little);
}

const testing = std.testing;

fn buildPack(gpa: Allocator, entries: []const Entry) ![]u8 {
    var builder: Builder = .empty;
    defer builder.deinit(gpa);
    for (entries) |e| try builder.add(gpa, e.name, e.data);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try builder.write(&out.writer);
    return gpa.dupe(u8, out.written());
}

test "entries round-trip through a pack" {
    const gpa = testing.allocator;
    const bytes = try buildPack(gpa, &.{
        .{ .name = "scenes/main.tscn", .data = "[node type=\"Node2D\" name=\"Root\"]\n" },
        .{ .name = "scenes/level2.tscn", .data = "second" },
        .{ .name = "empty", .data = "" },
    });

    var pack = try Pack.parse(gpa, bytes);
    defer pack.deinit();

    try testing.expectEqual(@as(usize, 3), pack.count());
    try testing.expectEqualStrings(
        "[node type=\"Node2D\" name=\"Root\"]\n",
        pack.get("scenes/main.tscn").?,
    );
    try testing.expectEqualStrings("second", pack.get("scenes/level2.tscn").?);
    try testing.expectEqualStrings("", pack.get("empty").?);
    try testing.expect(pack.get("nope") == null);
}

test "an empty pack is valid" {
    const gpa = testing.allocator;
    const bytes = try buildPack(gpa, &.{});

    var pack = try Pack.parse(gpa, bytes);
    defer pack.deinit();
    try testing.expectEqual(@as(usize, 0), pack.count());
    try testing.expect(pack.get("anything") == null);
}

test "binary data survives unchanged" {
    const gpa = testing.allocator;
    var blob: [512]u8 = undefined;
    for (&blob, 0..) |*b, i| b.* = @truncate(i *% 7);

    const bytes = try buildPack(gpa, &.{.{ .name = "blob", .data = &blob }});
    var pack = try Pack.parse(gpa, bytes);
    defer pack.deinit();

    try testing.expectEqualSlices(u8, &blob, pack.get("blob").?);
}

test "non-packs are rejected, not misread" {
    const gpa = testing.allocator;

    try testing.expectError(error.NotAPack, Pack.parse(gpa, try gpa.dupe(u8, "")));
    try testing.expectError(error.NotAPack, Pack.parse(gpa, try gpa.dupe(u8, "short")));
    try testing.expectError(
        error.NotAPack,
        Pack.parse(gpa, try gpa.dupe(u8, "NOTAPACK\x01\x00\x00\x00\x00\x00\x00\x00")),
    );
}

test "a future version is refused rather than guessed at" {
    const gpa = testing.allocator;
    const bytes = try buildPack(gpa, &.{.{ .name = "a", .data = "b" }});
    std.mem.writeInt(u32, bytes[8..12], version + 1, .little);

    try testing.expectError(error.UnsupportedVersion, Pack.parse(gpa, bytes));
}

test "corrupt offsets are caught instead of read out of bounds" {
    const gpa = testing.allocator;

    // A data offset past the end of the file.
    {
        const bytes = try buildPack(gpa, &.{.{ .name = "a", .data = "hello" }});
        std.mem.writeInt(u32, bytes[header_size + 8 ..][0..4], 0xffff_0000, .little);
        try testing.expectError(error.CorruptPack, Pack.parse(gpa, bytes));
    }
    // A length that overflows past the end.
    {
        const bytes = try buildPack(gpa, &.{.{ .name = "a", .data = "hello" }});
        std.mem.writeInt(u32, bytes[header_size + 12 ..][0..4], 0xffff_ffff, .little);
        try testing.expectError(error.CorruptPack, Pack.parse(gpa, bytes));
    }
    // More entries claimed than the directory can hold.
    {
        const bytes = try buildPack(gpa, &.{.{ .name = "a", .data = "hello" }});
        std.mem.writeInt(u32, bytes[12..16], 9999, .little);
        try testing.expectError(error.CorruptPack, Pack.parse(gpa, bytes));
    }
    // A truncated file: the directory says more than survives.
    {
        const full = try buildPack(gpa, &.{.{ .name = "scene", .data = "data" }});
        defer gpa.free(full);
        const cut = try gpa.dupe(u8, full[0 .. full.len - 3]);
        try testing.expectError(error.CorruptPack, Pack.parse(gpa, cut));
    }
}

test "appended packs are found, and their absence is not an error" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    const pack_bytes = try buildPack(gpa, &.{.{ .name = "scenes/main.tscn", .data = "hello" }});
    defer gpa.free(pack_bytes);

    // A stand-in for the runtime binary, with the pack and trailer appended.
    const prefix = "MZ this is a pretend executable";
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll(prefix);
        try out.writer.writeAll(pack_bytes);
        try writeTrailer(&out.writer, prefix.len);
        try tmp.dir.writeFile(io, .{ .sub_path = "game", .data = out.written() });
    }

    var pack = (try openAppended(gpa, io, tmp.dir, "game")).?;
    defer pack.deinit();
    try testing.expectEqualStrings("hello", pack.get("scenes/main.tscn").?);

    // A binary with no pack appended reads as "no pack", not as a failure.
    try tmp.dir.writeFile(io, .{ .sub_path = "bare", .data = "not an executable with a pack, just bytes" });
    try testing.expect((try openAppended(gpa, io, tmp.dir, "bare")) == null);
}

test "a trailer pointing outside the file is ignored" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.writeAll("some bytes that are not a pack at all");
    try writeTrailer(&out.writer, 0xffff_ffff_ffff);
    try tmp.dir.writeFile(io, .{ .sub_path = "bogus", .data = out.written() });

    try testing.expect((try openAppended(gpa, io, tmp.dir, "bogus")) == null);
}

test "a standalone pack file opens" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    const bytes = try buildPack(gpa, &.{.{ .name = "scenes/main.tscn", .data = "standalone" }});
    defer gpa.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "game.pck", .data = bytes });

    var pack = try openFile(gpa, io, tmp.dir, "game.pck");
    defer pack.deinit();
    try testing.expectEqualStrings("standalone", pack.get("scenes/main.tscn").?);
}
