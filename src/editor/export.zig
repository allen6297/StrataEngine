//! Export: turn a project into something you can hand to someone.
//!
//! A copy of `strata_runtime`, with the pack appended and the pack's offset in
//! the trailing 8 bytes. The runtime looks there first, so the result is one
//! file that runs on its own.
//!
//! Appending changes the bytes of a signed binary, which invalidates its
//! signature. Re-signing is attempted, but on macOS `codesign` refuses an
//! appended Mach-O outright — "main executable failed strict validation" —
//! because the trailing data sits outside what the format describes. The binary
//! still *runs* locally, so a refusal is reported rather than treated as fatal.
//!
//! Shipping on macOS therefore wants the pack beside the executable inside a
//! .app bundle rather than appended, which is the `game.pck` path the runtime
//! already looks in. That is why the runtime supports both.
//!
//! Building the runtime for the target on demand is not here yet. This copies
//! the runtime that was already built, so exporting for another platform still
//! needs `zig build -Dtarget=...` first.

const std = @import("std");
const Allocator = std.mem.Allocator;

const strata = @import("Strata");

const pack = strata.pack;

pub const Error = error{
    RuntimeNotFound,
    NoScenes,
    /// The file write failed; the underlying cause is on the writer.
    WriteFailed,
} || Allocator.Error || std.Io.Dir.ReadFileAllocError || std.Io.Dir.WriteFileError ||
    std.Io.File.SetPermissionsError;

pub const Options = struct {
    /// Where the runtime binary was built.
    runtime_path: []const u8 = "zig-out/bin/strata_runtime",
    /// Scene files to include. The first is the one the game boots into.
    scenes: []const []const u8,
    /// Path of the exported executable.
    output_path: []const u8,
    /// Re-sign after appending. Only meaningful on macOS.
    sign: bool = true,
};

pub const Report = struct {
    bytes_written: u64,
    entries: usize,
    /// Whether a signature was applied. False when signing was not asked for,
    /// or when the platform's signer refused the appended binary.
    signed: bool,
    /// Signing was attempted and refused. The export is still usable; it just
    /// carries no valid signature.
    sign_refused: bool = false,
};

pub fn run(gpa: Allocator, io: std.Io, options: Options) Error!Report {
    if (options.scenes.len == 0) return error.NoScenes;

    const runtime = std.Io.Dir.cwd().readFileAlloc(
        io,
        options.runtime_path,
        gpa,
        .limited(pack.max_pack_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.RuntimeNotFound,
        else => return err,
    };
    defer gpa.free(runtime);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var builder: pack.Builder = .empty;
    defer builder.deinit(gpa);

    // The boot entry names the scene to start, so the runtime does not have to
    // guess which of several scenes is the entry point.
    const boot_name = std.fs.path.basename(options.scenes[0]);
    try builder.add(gpa, pack.boot_entry, boot_name);

    for (options.scenes) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            gpa,
            .limited(strata.scene.loader.max_scene_bytes),
        );
        // Entries are keyed by base name, which is what a scene reference in a
        // pack will mean once scenes can reference each other.
        try builder.add(gpa, try a.dupe(u8, std.fs.path.basename(path)), text);
    }
    defer for (builder.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.name, pack.boot_entry)) gpa.free(@constCast(entry.data));
    };

    if (std.fs.path.dirname(options.output_path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }

    // Scoped so the file is closed exactly once, before signing: codesign has
    // to see the finished bytes, and closing twice is a use-after-free.
    const total = blk: {
        var file = try std.Io.Dir.cwd().createFile(io, options.output_path, .{});
        defer file.close(io);

        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        const w = &writer.interface;

        try w.writeAll(runtime);
        try builder.write(w);
        try pack.writeTrailer(w, runtime.len);
        try w.flush();

        // An exported game has to be executable, and createFile takes no mode.
        file.setPermissions(io, .executable_file) catch {};
        break :blk writer.pos;
    };

    var signed = false;
    var refused = false;
    if (options.sign and @import("builtin").os.tag == .macos) {
        signed = sign(gpa, io, options.output_path);
        refused = !signed;
    }

    return .{
        .bytes_written = total,
        .entries = builder.entries.items.len,
        .signed = signed,
        .sign_refused = refused,
    };
}

/// Attempts an ad-hoc signature. Returns false if it did not take.
///
/// Not an error: `codesign` rejects an appended Mach-O, and that outcome is
/// expected rather than exceptional. The export is still runnable, so failing
/// the whole thing here would be worse than reporting it.
fn sign(gpa: Allocator, io: std.Io, path: []const u8) bool {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "codesign", "--force", "--sign", "-", path },
    }) catch return false;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const testing = std.testing;

test "an export produces a runnable file with the pack appended" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    // Stand-ins, so this does not depend on a built runtime.
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = "PRETEND EXECUTABLE" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.tscn",
        .data = "[node type=\"Node2D\" name=\"Root\"]\n",
    });

    const runtime_path = try tmp.dir.realPathFileAlloc(io, "runtime", gpa);
    defer gpa.free(runtime_path);
    const scene_path = try tmp.dir.realPathFileAlloc(io, "main.tscn", gpa);
    defer gpa.free(scene_path);
    const out_path = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(runtime_path).?, "game" });
    defer gpa.free(out_path);

    const report = try run(gpa, io, .{
        .runtime_path = runtime_path,
        .scenes = &.{scene_path},
        .output_path = out_path,
        // Signing a text file would fail, and it is not what this checks.
        .sign = false,
    });
    // The boot entry plus the scene.
    try testing.expectEqual(@as(usize, 2), report.entries);

    var mounted = (try pack.openAppended(gpa, io, .cwd(), out_path)).?;
    defer mounted.deinit();

    try testing.expectEqualStrings("main.tscn", mounted.get(pack.boot_entry).?);
    try testing.expectEqualStrings(
        "[node type=\"Node2D\" name=\"Root\"]\n",
        mounted.get("main.tscn").?,
    );

    // The runtime's own bytes are still at the front and untouched, which is
    // what makes the exported file executable.
    const written = try std.Io.Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(1 << 20));
    defer gpa.free(written);
    try testing.expectEqualStrings("PRETEND EXECUTABLE", written[0.."PRETEND EXECUTABLE".len]);
}

test "exporting without scenes is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.NoScenes, run(gpa, std.testing.io, .{
        .scenes = &.{},
        .output_path = "unused",
        .sign = false,
    }));
}

test "a missing runtime is reported clearly" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "main.tscn", .data = "x" });
    const scene_path = try tmp.dir.realPathFileAlloc(io, "main.tscn", gpa);
    defer gpa.free(scene_path);

    try testing.expectError(error.RuntimeNotFound, run(gpa, io, .{
        .runtime_path = "does/not/exist",
        .scenes = &.{scene_path},
        .output_path = "unused",
        .sign = false,
    }));
}
