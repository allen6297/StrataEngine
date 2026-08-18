//! Asset identity and import.
//!
//! Scenes reference assets by a stable ID, never by path, so a file can be
//! moved or renamed without breaking anything that points at it. The ID lives
//! in a `.import` sidecar next to the file — `art/player.png.import` — and a
//! scan of the project builds the ID-to-path map from those sidecars.
//!
//! **IDs are minted, not derived from content.** A content hash changes the
//! moment you edit the file, which would break every scene referencing it —
//! the exact opposite of what a stable ID is for. So an ID is generated once,
//! written to the sidecar, and never changes again.
//!
//! Import v1 records where the file is and what it is. Converting to a
//! compressed GPU format is a real win later and a distraction now.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const image = @import("assets/image.zig");

/// A stable asset ID, written in scene files as `asset("a3f9e2c1")`.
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

pub const Kind = enum {
    texture,
    audio,
    /// A file with a sidecar whose kind this build does not know. Kept rather
    /// than dropped, so an older engine does not silently lose a newer
    /// project's assets.
    unknown,
};

pub const sidecar_suffix = ".import";

/// What a `.import` sidecar holds. ZON, per the rule that ZON covers config
/// with a known schema.
pub const Sidecar = struct {
    /// Hex, matching how IDs appear in scene files, so the two are greppable
    /// against each other.
    id: []const u8,
    kind: []const u8 = "texture",
};

pub const Asset = struct {
    id: AssetId,
    kind: Kind,
    /// Path to the source file, relative to the project root.
    path: []const u8,
};

pub const Error = error{
    MalformedSidecar,
} || Allocator.Error;

/// Everything the project knows about, keyed by ID.
pub const Library = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    assets: std.ArrayList(Asset) = .empty,

    pub fn init(gpa: Allocator) Library {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Library) void {
        self.assets.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Library, id: AssetId) ?Asset {
        if (id == .none) return null;
        for (self.assets.items) |asset| {
            if (asset.id == id) return asset;
        }
        return null;
    }

    pub fn findByPath(self: *const Library, path: []const u8) ?Asset {
        for (self.assets.items) |asset| {
            if (std.mem.eql(u8, asset.path, path)) return asset;
        }
        return null;
    }

    pub fn count(self: *const Library) usize {
        return self.assets.items.len;
    }

    pub fn add(self: *Library, id: AssetId, kind: Kind, path: []const u8) Allocator.Error!void {
        try self.assets.append(self.gpa, .{
            .id = id,
            .kind = kind,
            .path = try self.arena.allocator().dupe(u8, path),
        });
    }
};

/// Whether this file is something the engine imports.
pub fn kindForPath(path: []const u8) ?Kind {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg" }) |texture_ext| {
        if (std.ascii.eqlIgnoreCase(ext, texture_ext)) return .texture;
    }
    inline for (.{".wav"}) |audio_ext| {
        if (std.ascii.eqlIgnoreCase(ext, audio_ext)) return .audio;
    }
    return null;
}

fn parseKind(text: []const u8) Kind {
    if (std.mem.eql(u8, text, "texture")) return .texture;
    if (std.mem.eql(u8, text, "audio")) return .audio;
    return .unknown;
}

pub const ScanError = Error || std.Io.Dir.ReadFileAllocError ||
    std.Io.Dir.WriteFileError || std.Io.Dir.OpenError;

pub const ScanResult = struct {
    found: usize,
    /// Files that had no sidecar and were given one. A first scan of an
    /// existing project imports everything; later scans should report zero.
    imported: usize,
};

/// Walks `dir`, importing anything the engine recognises.
///
/// A file with no sidecar gets one, with a freshly minted ID. A file that
/// already has one keeps its ID — that is the whole point, and re-minting on
/// every scan would break every scene overnight.
pub fn scan(
    library: *Library,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    rng: *std.Random,
) ScanError!ScanResult {
    var result: ScanResult = .{ .found = 0, .imported = 0 };

    var root = try dir.openDir(io, sub_path, .{ .iterate = true });
    defer root.close(io);

    var walker = try root.walk(library.gpa);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const kind = kindForPath(entry.path) orelse continue;

        const full = try std.fs.path.join(library.gpa, &.{ sub_path, entry.path });
        defer library.gpa.free(full);

        const sidecar_path = try std.fmt.allocPrint(
            library.gpa,
            "{s}{s}",
            .{ full, sidecar_suffix },
        );
        defer library.gpa.free(sidecar_path);

        const id = readSidecar(library.gpa, io, dir, sidecar_path) catch |err| switch (err) {
            error.FileNotFound => blk: {
                const minted = mint(rng);
                try writeSidecar(library.gpa, io, dir, sidecar_path, minted, kind);
                result.imported += 1;
                break :blk minted;
            },
            else => return err,
        };

        try library.add(id, kind, full);
        result.found += 1;
    }

    return result;
}

/// A random 64-bit value. Collisions are not a practical concern at project
/// scale, and the alternative — a counter — collides the moment two people
/// import assets on separate branches.
pub fn mint(rng: *std.Random) AssetId {
    while (true) {
        const value = rng.int(u64);
        if (value != 0) return @enumFromInt(value);
    }
}

const ReadSidecarError = Error || std.Io.Dir.ReadFileAllocError;

fn readSidecar(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) ReadSidecarError!AssetId {
    const text = try dir.readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(text);

    const text_z = try gpa.dupeZ(u8, text);
    defer gpa.free(text_z);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const sidecar = std.zon.parse.fromSliceAlloc(
        Sidecar,
        arena.allocator(),
        text_z,
        null,
        .{},
    ) catch return error.MalformedSidecar;

    return AssetId.parse(sidecar.id) catch error.MalformedSidecar;
}

fn writeSidecar(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    id: AssetId,
    kind: Kind,
) (Allocator.Error || std.Io.Dir.WriteFileError)!void {
    var hex: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&hex);
    id.format(&writer) catch unreachable;

    const text = try std.fmt.allocPrint(
        gpa,
        ".{{\n    .id = \"{s}\",\n    .kind = \"{s}\",\n}}\n",
        .{ writer.buffered(), @tagName(kind) },
    );
    defer gpa.free(text);

    try dir.writeFile(io, .{ .sub_path = path, .data = text });
}

const testing = std.testing;

test "asset ids round-trip through hex" {
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "0", "a3f9e2c1", "ffffffffffffffff", "1" }) |text| {
        const id = try AssetId.parse(text);
        const printed = try std.fmt.bufPrint(&buf, "{f}", .{id});
        try testing.expectEqualStrings(text, printed);
    }
}

test "malformed asset ids are rejected" {
    for ([_][]const u8{ "", "xyz", "12345678901234567", "-1", "0x5" }) |text| {
        try testing.expectError(error.InvalidAssetId, AssetId.parse(text));
    }
}

test "only recognised extensions import" {
    try testing.expectEqual(Kind.texture, kindForPath("art/player.png").?);
    try testing.expectEqual(Kind.texture, kindForPath("A.PNG").?);
    try testing.expectEqual(Kind.texture, kindForPath("x.jpeg").?);
    try testing.expect(kindForPath("scenes/main.tscn") == null);
    try testing.expect(kindForPath("notes.txt") == null);
    try testing.expect(kindForPath("noextension") == null);
}

test "minted ids are never the null id" {
    var prng: std.Random.DefaultPrng = .init(1);
    var rng = prng.random();
    for (0..1000) |_| {
        try testing.expect(mint(&rng) != .none);
    }
}

test "a scan imports once and keeps ids afterwards" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "project/art");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/art/player.png", .data = "not really a png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/art/tile.png", .data = "also not" });
    // Not an asset, and must not be imported.
    try tmp.dir.writeFile(io, .{ .sub_path = "project/main.tscn", .data = "scene" });

    var prng: std.Random.DefaultPrng = .init(0xA55E7);
    var rng = prng.random();

    var first: Library = .init(gpa);
    defer first.deinit();
    const a = try scan(&first, io, tmp.dir, "project", &rng);
    try testing.expectEqual(@as(usize, 2), a.found);
    try testing.expectEqual(@as(usize, 2), a.imported);

    // A second scan finds the same assets and imports nothing new, because the
    // sidecars already exist.
    var second: Library = .init(gpa);
    defer second.deinit();
    const b = try scan(&second, io, tmp.dir, "project", &rng);
    try testing.expectEqual(@as(usize, 2), b.found);
    try testing.expectEqual(@as(usize, 0), b.imported);

    // And crucially the ids are the same ones. Re-minting on every scan would
    // break every scene referencing them.
    for (first.assets.items) |asset| {
        const same = second.findByPath(asset.path) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(asset.id, same.id);
        try testing.expectEqual(Kind.texture, same.kind);
    }
}

test "an id survives the file being renamed" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/old.png", .data = "x" });

    var prng: std.Random.DefaultPrng = .init(7);
    var rng = prng.random();

    var before: Library = .init(gpa);
    defer before.deinit();
    _ = try scan(&before, io, tmp.dir, "project", &rng);
    const original = before.assets.items[0].id;

    // Rename the file and its sidecar, the way anyone reorganising a project
    // would.
    try tmp.dir.rename("project/old.png", tmp.dir, "project/new.png", io);
    try tmp.dir.rename("project/old.png.import", tmp.dir, "project/new.png.import", io);

    var after: Library = .init(gpa);
    defer after.deinit();
    _ = try scan(&after, io, tmp.dir, "project", &rng);

    try testing.expectEqual(original, after.assets.items[0].id);
    try testing.expectEqualStrings("project/new.png", after.assets.items[0].path);
    // Which is the point: a scene holding this id still resolves.
    try testing.expect(after.find(original) != null);
}

test "a corrupt sidecar is reported rather than silently re-minted" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/a.png", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/a.png.import", .data = "this is not zon" });

    var prng: std.Random.DefaultPrng = .init(3);
    var rng = prng.random();
    var library: Library = .init(gpa);
    defer library.deinit();

    // Quietly minting a new id here would change the asset's identity and
    // break every scene pointing at it — exactly the failure the sidecar
    // exists to prevent.
    try testing.expectError(
        error.MalformedSidecar,
        scan(&library, io, tmp.dir, "project", &rng),
    );
}

test "lookups by id and path agree" {
    const gpa = testing.allocator;
    var library: Library = .init(gpa);
    defer library.deinit();

    const id: AssetId = @enumFromInt(0xabc);
    try library.add(id, .texture, "art/a.png");

    try testing.expectEqual(@as(usize, 1), library.count());
    try testing.expectEqualStrings("art/a.png", library.find(id).?.path);
    try testing.expectEqual(id, library.findByPath("art/a.png").?.id);
    try testing.expect(library.find(.none) == null);
    try testing.expect(library.find(@enumFromInt(0xdead)) == null);
    try testing.expect(library.findByPath("nope.png") == null);
}
