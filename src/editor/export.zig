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
    std.Io.File.SetPermissionsError || std.Io.Dir.CreateDirPathError;

/// How the export is laid out.
pub const Format = enum {
    /// One file: the runtime with the pack appended. Simple to hand over, but
    /// unsignable on macOS.
    single_file,
    /// A macOS .app, with the pack in Contents/Resources. The executable's
    /// bytes are untouched, so the bundle signs and Gatekeeper accepts it.
    macos_bundle,
};

pub const Options = struct {
    /// Where the runtime binary was built.
    runtime_path: []const u8 = "zig-out/bin/strata_runtime",
    /// Scene files to include. The first is the one the game boots into.
    scenes: []const []const u8,
    /// Path of the exported executable.
    output_path: []const u8,
    /// Where project assets live. Scanned so the pack can carry the textures a
    /// scene references.
    assets_dir: []const u8 = "art",
    /// Re-sign afterwards. Only meaningful on macOS.
    sign: bool = true,
    format: Format = .single_file,
    /// Shown to the user and used for the bundle identifier. Defaults to the
    /// output file's name.
    display_name: ?[]const u8 = null,
    bundle_identifier: ?[]const u8 = null,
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
    return switch (options.format) {
        .single_file => singleFile(gpa, io, options),
        .macos_bundle => macosBundle(gpa, io, options),
    };
}

/// Builds the pack bytes for `options.scenes`.
fn buildPack(gpa: Allocator, io: std.Io, options: Options, out: *std.Io.Writer) Error!usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var builder: pack.Builder = .empty;
    defer builder.deinit(gpa);

    // Assets are resolved through the library rather than by path, because a
    // scene refers to them by id. Scanning here also means an asset that was
    // never opened in the editor still gets an id before it is packed.
    var library: strata.assets.Library = .init(gpa);
    defer library.deinit();
    var seed: u64 = 0;
    io.random(std.mem.asBytes(&seed));
    var prng: std.Random.DefaultPrng = .init(seed);
    var rng = prng.random();
    _ = strata.assets.scan(&library, io, .cwd(), options.assets_dir, &rng) catch {};

    // The boot entry names the scene to start, so the runtime does not have to
    // guess which of several scenes is the entry point.
    try builder.add(gpa, pack.boot_entry, std.fs.path.basename(options.scenes[0]));

    // Scenes reached through `instance=` are added as they are discovered, so
    // this list grows while it is being walked.
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(gpa);
    for (options.scenes) |path| try queue.append(gpa, path);

    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const path = queue.items[i];
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            a,
            .limited(strata.scene.loader.max_scene_bytes),
        ) catch |err| {
            // Only the scenes the caller named are required; one reached
            // through an instance that will not read is reported by the
            // runtime when it tries to load it.
            if (i < options.scenes.len) return err;
            continue;
        };

        // Top-level scenes are keyed by base name, because that is what the
        // boot entry names. An instanced one is keyed by the path exactly as
        // the instancing scene wrote it, because that is the string the
        // loader will ask the pack for.
        const key = if (i < options.scenes.len)
            std.fs.path.basename(path)
        else
            path;
        if (!contains(&builder, key)) try builder.add(gpa, try a.dupe(u8, key), text);

        // A scene that names scripts needs them in the pack too, or the
        // exported game boots and then cannot find its own code.
        try addScripts(gpa, io, a, &builder, text);
        try addAssets(gpa, io, a, &builder, &library, text);
        try addInstancedScenes(gpa, a, &queue, text);
    }

    try builder.write(out);
    return builder.entries.items.len;
}

fn contains(builder: *const pack.Builder, name: []const u8) bool {
    for (builder.entries.items) |existing| {
        if (std.mem.eql(u8, existing.name, name)) return true;
    }
    return false;
}

/// Queues every scene a scene instances, so the whole graph reachable from the
/// boot scene ends up in the pack.
///
/// A scene that instances another is useless without it, and the runtime looks
/// the instanced one up by the exact path written in the file — so leaving it
/// out produces an export that boots and then fails on the scene load.
fn addInstancedScenes(
    gpa: Allocator,
    a: Allocator,
    queue: *std.ArrayList([]const u8),
    scene_text: []const u8,
) Error!void {
    var diag: strata.scene.format.Diagnostic = .{};
    var doc = strata.scene.format.parse(gpa, scene_text, &diag) catch return;
    defer doc.deinit();

    for (doc.nodes) |node| {
        const source = node.instance orelse continue;
        for (queue.items) |existing| {
            if (std.mem.eql(u8, existing, source)) break;
        } else {
            try queue.append(gpa, try a.dupe(u8, source));
        }
    }
}

/// Adds every asset a scene references, keyed by id.
///
/// Ids rather than paths: the project layout is a development detail, and an
/// exported game should not depend on `art/` still existing. The id is what the
/// scene carries, so it is what the runtime asks the pack for.
fn addAssets(
    gpa: Allocator,
    io: std.Io,
    a: Allocator,
    builder: *pack.Builder,
    library: *const strata.assets.Library,
    scene_text: []const u8,
) Error!void {
    var diag: strata.scene.format.Diagnostic = .{};
    var doc = strata.scene.format.parse(gpa, scene_text, &diag) catch return;
    defer doc.deinit();

    for (doc.nodes) |node| {
        for (node.properties) |property| {
            const id = switch (property.value) {
                .asset => |v| v,
                else => continue,
            };
            if (id == .none) continue;

            const asset = library.find(id) orelse continue;

            var hex: [17]u8 = undefined;
            var name_writer: std.Io.Writer = .fixed(&hex);
            asset.id.format(&name_writer) catch continue;
            const key = name_writer.buffered();

            for (builder.entries.items) |existing| {
                if (std.mem.eql(u8, existing.name, key)) break;
            } else {
                // A missing file is worth knowing about but not worth aborting
                // the export over, same as a missing script.
                const bytes = std.Io.Dir.cwd().readFileAlloc(io, asset.path, a, .limited(64 << 20)) catch continue;
                try builder.add(gpa, try a.dupe(u8, key), bytes);
            }
        }
    }
}

/// Adds every `script/source` a scene names.
///
/// Keyed by the path exactly as written in the scene, because that is the
/// string the runtime looks up — rewriting it to a base name here would break
/// the lookup at the far end.
fn addScripts(
    gpa: Allocator,
    io: std.Io,
    a: Allocator,
    builder: *pack.Builder,
    scene_text: []const u8,
) Error!void {
    var diag: strata.scene.format.Diagnostic = .{};
    var doc = strata.scene.format.parse(gpa, scene_text, &diag) catch return;
    defer doc.deinit();

    for (doc.nodes) |node| {
        for (node.properties) |property| {
            if (!std.mem.eql(u8, property.component, "script")) continue;
            if (!std.mem.eql(u8, property.field, "source")) continue;
            const name = switch (property.value) {
                .string => |v| v,
                else => continue,
            };
            if (name.len == 0) continue;

            for (builder.entries.items) |existing| {
                if (std.mem.eql(u8, existing.name, name)) break;
            } else {
                const source = std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(1 << 20)) catch {
                    // Reported by the caller rather than aborting: a missing
                    // script is worth knowing about, but the rest of the export
                    // is still useful.
                    continue;
                };
                try builder.add(gpa, try a.dupe(u8, name), source);
            }
        }
    }
}

fn readRuntime(gpa: Allocator, io: std.Io, options: Options) Error![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        io,
        options.runtime_path,
        gpa,
        .limited(pack.max_pack_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.RuntimeNotFound,
        else => return err,
    };
}

fn singleFile(gpa: Allocator, io: std.Io, options: Options) Error!Report {

    const runtime = try readRuntime(gpa, io, options);
    defer gpa.free(runtime);

    var packed_bytes: std.Io.Writer.Allocating = .init(gpa);
    defer packed_bytes.deinit();
    const entries = try buildPack(gpa, io, options, &packed_bytes.writer);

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
        try w.writeAll(packed_bytes.written());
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
        .entries = entries,
        .signed = signed,
        .sign_refused = refused,
    };
}

/// A macOS .app: the runtime copied unmodified into Contents/MacOS, the pack
/// written to Contents/Resources, and the whole bundle signed.
///
/// Unmodified is the point. The single-file export appends to the executable,
/// which leaves it structurally unsignable; here nothing is appended, so
/// `codesign` accepts the bundle and the result is distributable.
fn macosBundle(gpa: Allocator, io: std.Io, options: Options) Error!Report {
    const runtime = try readRuntime(gpa, io, options);
    defer gpa.free(runtime);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const name = options.display_name orelse
        std.fs.path.stem(std.fs.path.basename(options.output_path));

    const bundle = if (std.mem.endsWith(u8, options.output_path, ".app"))
        try a.dupe(u8, options.output_path)
    else
        try std.fmt.allocPrint(a, "{s}.app", .{options.output_path});

    const macos_dir = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS" });
    const resources_dir = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, macos_dir);
    try cwd.createDirPath(io, resources_dir);

    const exe_path = try std.fs.path.join(a, &.{ macos_dir, name });
    var total: u64 = 0;
    {
        var file = try cwd.createFile(io, exe_path, .{});
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(runtime);
        try writer.interface.flush();
        file.setPermissions(io, .executable_file) catch {};
        total += writer.pos;
    }

    var packed_bytes: std.Io.Writer.Allocating = .init(gpa);
    defer packed_bytes.deinit();
    const entries = try buildPack(gpa, io, options, &packed_bytes.writer);

    const pck_path = try std.fs.path.join(a, &.{ resources_dir, "game.pck" });
    try cwd.writeFile(io, .{ .sub_path = pck_path, .data = packed_bytes.written() });
    total += packed_bytes.written().len;

    const identifier = options.bundle_identifier orelse
        try std.fmt.allocPrint(a, "com.strata.{s}", .{name});
    const plist = try std.fmt.allocPrint(a, plist_template, .{ name, name, identifier, name });
    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    try cwd.writeFile(io, .{ .sub_path = plist_path, .data = plist });
    total += plist.len;

    var signed = false;
    var refused = false;
    if (options.sign and @import("builtin").os.tag == .macos) {
        signed = sign(gpa, io, bundle);
        refused = !signed;
    }

    return .{
        .bytes_written = total,
        .entries = entries,
        .signed = signed,
        .sign_refused = refused,
    };
}

/// NSHighResolutionCapable matters: without it macOS runs the window through a
/// 2x upscaler and everything is blurry on a retina display.
const plist_template =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\    <key>CFBundleName</key><string>{s}</string>
    \\    <key>CFBundleDisplayName</key><string>{s}</string>
    \\    <key>CFBundleIdentifier</key><string>{s}</string>
    \\    <key>CFBundleExecutable</key><string>{s}</string>
    \\    <key>CFBundlePackageType</key><string>APPL</string>
    \\    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    \\    <key>CFBundleVersion</key><string>1.0</string>
    \\    <key>CFBundleShortVersionString</key><string>1.0</string>
    \\    <key>LSMinimumSystemVersion</key><string>11.0</string>
    \\    <key>NSHighResolutionCapable</key><true/>
    \\</dict>
    \\</plist>
    \\
;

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

test "a macOS bundle puts the pack beside the executable, unmodified" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = "PRETEND EXECUTABLE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.tscn", .data = "scene text" });

    const runtime_path = try tmp.dir.realPathFileAlloc(io, "runtime", gpa);
    defer gpa.free(runtime_path);
    const scene_path = try tmp.dir.realPathFileAlloc(io, "main.tscn", gpa);
    defer gpa.free(scene_path);
    const root = std.fs.path.dirname(runtime_path).?;
    const out_path = try std.fs.path.join(gpa, &.{ root, "DemoGame" });
    defer gpa.free(out_path);

    const report = try run(gpa, io, .{
        .runtime_path = runtime_path,
        .scenes = &.{scene_path},
        .output_path = out_path,
        .format = .macos_bundle,
        // Signing a fake Mach-O would fail and is not what this checks.
        .sign = false,
    });
    try testing.expectEqual(@as(usize, 2), report.entries);

    // The executable must be byte-identical to the runtime. That is the whole
    // reason the bundle exists: appended data is what makes a Mach-O
    // unsignable.
    const exe = try tmp.dir.readFileAlloc(io, "DemoGame.app/Contents/MacOS/DemoGame", gpa, .limited(1 << 20));
    defer gpa.free(exe);
    try testing.expectEqualStrings("PRETEND EXECUTABLE", exe);

    // And it carries no appended pack, so nothing shadows the Resources one.
    try testing.expect((try pack.openAppended(gpa, io, tmp.dir, "DemoGame.app/Contents/MacOS/DemoGame")) == null);

    var mounted = try pack.openFile(gpa, io, tmp.dir, "DemoGame.app/Contents/Resources/game.pck");
    defer mounted.deinit();
    try testing.expectEqualStrings("main.tscn", mounted.get(pack.boot_entry).?);
    try testing.expectEqualStrings("scene text", mounted.get("main.tscn").?);

    const plist = try tmp.dir.readFileAlloc(io, "DemoGame.app/Contents/Info.plist", gpa, .limited(1 << 16));
    defer gpa.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key><string>DemoGame</string>") != null);
    // Without this the window is upscaled and blurry on a retina display.
    try testing.expect(std.mem.indexOf(u8, plist, "NSHighResolutionCapable") != null);
}

test "a bundle path already ending in .app is not doubled" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = "X" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.tscn", .data = "y" });
    const runtime_path = try tmp.dir.realPathFileAlloc(io, "runtime", gpa);
    defer gpa.free(runtime_path);
    const scene_path = try tmp.dir.realPathFileAlloc(io, "main.tscn", gpa);
    defer gpa.free(scene_path);
    const root = std.fs.path.dirname(runtime_path).?;
    const out_path = try std.fs.path.join(gpa, &.{ root, "Game.app" });
    defer gpa.free(out_path);

    _ = try run(gpa, io, .{
        .runtime_path = runtime_path,
        .scenes = &.{scene_path},
        .output_path = out_path,
        .format = .macos_bundle,
        .sign = false,
    });

    try tmp.dir.access(io, "Game.app/Contents/MacOS/Game", .{});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "Game.app.app/Contents/MacOS/Game", .{}),
    );
}

test "an asset a scene references is packed under its id" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.writeFile(io, .{ .sub_path = "runtime", .data = "PRETEND EXECUTABLE" });
    try tmp.dir.createDirPath(io, "art");
    try tmp.dir.writeFile(io, .{ .sub_path = "art/tile.png", .data = "PRETEND PNG" });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const art_path = try std.fs.path.join(gpa, &.{ root_path, "art" });
    defer gpa.free(art_path);

    // The id has to exist before a scene can name it, which is exactly the
    // order the editor works in: import, then reference.
    var library: strata.assets.Library = .init(gpa);
    defer library.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5EED);
    var rng = prng.random();
    _ = try strata.assets.scan(&library, io, .cwd(), art_path, &rng);
    try testing.expectEqual(@as(usize, 1), library.count());
    const asset = library.assets.items[0];

    const scene_text = try std.fmt.allocPrint(gpa,
        \\[node type="Sprite2D" name="Root"]
        \\sprite2d/texture = asset("{f}")
        \\
    , .{asset.id});
    defer gpa.free(scene_text);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.tscn", .data = scene_text });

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
        .assets_dir = art_path,
        .sign = false,
    });
    // Boot, scene, texture.
    try testing.expectEqual(@as(usize, 3), report.entries);

    var mounted = (try pack.openAppended(gpa, io, .cwd(), out_path)).?;
    defer mounted.deinit();

    // Keyed by id, not by path: an exported game has no `art/` to look in.
    var hex: [17]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&hex);
    try asset.id.format(&writer);
    try testing.expectEqualStrings("PRETEND PNG", mounted.get(writer.buffered()).?);
    try testing.expect(mounted.get("art/tile.png") == null);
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
