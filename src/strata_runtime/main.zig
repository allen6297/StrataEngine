//! `strata_runtime`: the binary a shipped game runs on.
//!
//! No editor, no dvui. It links the engine and nothing else, which is the whole
//! point — export copies this, appends a pack file, and the result is the game.
//!
//! It is also what proves the draw list is an abstraction rather than a detour.
//! The editor viewport submits that list through dvui so it composites with the
//! UI; this submits the same list through the engine's own SDL_GPU pass. Two
//! consumers, one list.

const std = @import("std");
const Io = std.Io;

const strata = @import("Strata");

const Options = struct {
    /// Scene to load and run.
    scene: ?[]const u8 = null,
    /// Stop after this many frames. 0 runs until the window closes.
    frames: u32 = 0,
    width: u32 = 1280,
    height: u32 = 720,
    /// Run the frame loop with no window, for checking the non-rendering half.
    headless: bool = false,
    /// Write the last frame to this path as a BMP. The runtime has no dvui, so
    /// this goes through GPU readback rather than dvui.Picture.
    screenshot: ?[:0]const u8 = null,
};

/// Uploads any texture a sprite references that the renderer has not seen.
///
/// Driven by what the scene actually uses rather than by the whole library, so
/// an unused asset costs nothing.
fn loadPendingTextures(
    gpa: std.mem.Allocator,
    io: std.Io,
    renderer: *strata.render.gpu.Renderer,
    world: *strata.World,
    library: *strata.assets.Library,
    mounted: ?*strata.pack.Pack,
) !void {
    const pool = world.pool(strata.render.Sprite2D) orelse return;

    for (pool.values()) |sprite| {
        if (sprite.texture == .none) continue;
        if (renderer.textures.contains(sprite.texture) or renderer.failed.contains(sprite.texture)) continue;

        var hex: [17]u8 = undefined;
        var name_writer: std.Io.Writer = .fixed(&hex);
        sprite.texture.format(&name_writer) catch continue;
        const key = name_writer.buffered();

        const bytes: []const u8 = blk: {
            // In a pack, textures are keyed by their asset id — the path they
            // came from is a development detail that does not ship.
            if (mounted) |p| break :blk p.get(key) orelse continue;

            const asset = library.find(sprite.texture) orelse continue;
            break :blk std.Io.Dir.cwd().readFileAlloc(io, asset.path, gpa, .limited(64 << 20)) catch continue;
        };

        renderer.loadTexture(sprite.texture, bytes) catch |err| {
            std.log.err("texture {s}: {s} ({s})", .{
                key,
                @errorName(err),
                strata.assets.image.lastError(),
            });
        };
    }
}

/// Serves script source from the mounted pack, falling back to the working
/// directory when running loose.
const ScriptSources = struct {
    pack: ?*strata.pack.Pack,
    io: std.Io,
    gpa: std.mem.Allocator,

    fn sources(self: *ScriptSources) strata.script.Sources {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *ScriptSources = @ptrCast(@alignCast(ctx.?));
        if (self.pack) |p| return p.get(name);

        // Leaked deliberately: the source has to outlive the Session that
        // compiled it, and the process owns it either way.
        return std.Io.Dir.cwd().readFileAlloc(self.io, name, self.gpa, .limited(1 << 20)) catch null;
    }
};

/// Serves instanced scenes from the mounted pack, falling back to the working
/// directory. Same split as scripts, for the same reason: a dev run and a
/// shipped game must resolve the same names.
const SceneSources = struct {
    pack: ?*strata.pack.Pack,
    io: std.Io,

    fn sources(self: *SceneSources) strata.scene.instance.Sources {
        return .{ .ctx = self, .read = read };
    }

    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?[]const u8 {
        const self: *SceneSources = @ptrCast(@alignCast(ctx.?));
        if (self.pack) |p| return p.get(path);

        const dir: strata.scene.instance.DirSources = .{ .io = self.io, .dir = .cwd() };
        return dir.sources().read(@constCast(&dir), a, path);
    }
};

/// Directory holding this executable, via SDL so it does not depend on the
/// working directory. SDL owns the string.
fn basePath() ?[]const u8 {
    const raw = strata.platform.c.SDL_GetBasePath() orelse return null;
    return std.mem.span(raw);
}

pub fn main(init: std.process.Init) !void {
    const gpa: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);

    var options: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--frames")) {
            i += 1;
            if (i == args.len) return error.MissingFrameCount;
            options.frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--headless")) {
            options.headless = true;
        } else if (std.mem.eql(u8, arg, "--width")) {
            i += 1;
            if (i == args.len) return error.MissingWidth;
            options.width = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--height")) {
            i += 1;
            if (i == args.len) return error.MissingHeight;
            options.height = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--screenshot")) {
            i += 1;
            if (i == args.len) return error.MissingScreenshotPath;
            options.screenshot = try gpa.dupeZ(u8, args[i]);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.log.err("unknown argument '{s}'", .{arg});
            return error.BadUsage;
        } else {
            // A bare path is the scene, so `strata_runtime game.tscn` works.
            options.scene = arg;
        }
    }

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var world: strata.World = .init(gpa);
    defer world.deinit();
    var tree: strata.Hierarchy = .empty;
    defer tree.deinit(gpa);
    var commands: strata.CommandBuffer = .init(gpa);
    defer commands.deinit();

    var scene: ?strata.scene.Scene = null;
    defer if (scene) |*s| s.deinit(gpa);

    // A shipped game carries its content: appended to this binary, or in a
    // game.pck beside it. A scene path on the command line is the development
    // path, and loses to a mounted pack so an exported game cannot be pointed
    // at someone else's content.
    var mounted = try strata.pack.mount(
        gpa,
        init.io,
        if (args.len > 0) args[0] else null,
        basePath(),
    );
    defer if (mounted) |*p| p.deinit();

    var source_name: []const u8 = "";
    const source: ?[]const u8 = blk: {
        if (mounted) |*p| {
            const boot = p.get(strata.pack.boot_entry) orelse {
                std.log.err("pack has no '{s}' entry naming the scene to start", .{strata.pack.boot_entry});
                return error.PackHasNoBootScene;
            };
            source_name = boot;
            break :blk p.get(boot) orelse {
                std.log.err("pack boots '{s}', which it does not contain", .{boot});
                return error.PackHasNoBootScene;
            };
        }
        if (options.scene) |path| {
            source_name = path;
            break :blk try std.Io.Dir.cwd().readFileAlloc(
                init.io,
                path,
                gpa,
                .limited(strata.scene.loader.max_scene_bytes),
            );
        }
        break :blk null;
    };

    var scene_sources: SceneSources = .{ .pack = if (mounted) |*p| p else null, .io = init.io };

    if (source) |text| {
        var diag: strata.scene.format.Diagnostic = .{};
        scene = strata.scene.loader.loadSourceWithOptions(
            gpa,
            &world,
            &tree,
            strata.scene.builtin_registry,
            text,
            .{ .sources = scene_sources.sources() },
            &diag,
        ) catch |err| {
            std.log.err("{s}:{d}:{d}: {s}", .{ source_name, diag.line, diag.column, diag.message() });
            return err;
        };
    }

    // Scripts come from the pack when there is one, and from disk otherwise,
    // so a dev run and a shipped game behave the same way.
    var script_sources: ScriptSources = .{ .pack = if (mounted) |*p| p else null, .io = init.io, .gpa = gpa };
    var scripts: strata.script.System = .init(gpa, &world, .{
        .sources = script_sources.sources(),
        // Structural changes from scripts land here and apply at the frame
        // boundary, like every other structural change.
        .commands = &commands,
    });
    defer scripts.deinit();

    // Textures come from the pack when there is one, and from the project
    // directory otherwise. Loaded on first use rather than up front, so a scene
    // only pays for what it shows.
    var library: strata.assets.Library = .init(gpa);
    defer library.deinit();
    if (mounted == null) {
        var seed: u64 = 0;
        init.io.random(std.mem.asBytes(&seed));
        var prng: std.Random.DefaultPrng = .init(seed);
        var rng = prng.random();
        _ = strata.assets.scan(&library, init.io, .cwd(), "art", &rng) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("asset scan: {s}", .{@errorName(err)}),
        };
    }

    // The runtime always simulates; a scene with no bodies simply has nothing
    // to step. The editor is the one that deliberately does not.
    var physics: strata.physics.Server2D = .init(.{});
    defer physics.deinit();
    var clock: strata.app.Clock = .{};

    var stage: strata.app.Stage = .{
        .world = &world,
        .tree = &tree,
        .commands = &commands,
        .gpa = gpa,
        .physics = &physics,
        .clock = &clock,
    };

    if (options.headless) {
        var frame: u32 = 0;
        while (options.frames == 0 or frame < options.frames) : (frame += 1) {
            // A fixed interval rather than a measured one: headless runs are
            // for determinism, and there is no display to keep up with.
            stage.dt = 1.0 / 60.0;
            scripts.step(stage.dt);
            try strata.app.step(stage);
        }
        try stdout.print("strata_runtime: {d} headless frames, {d} nodes, {s}, scripting: {s}\n", .{
            frame,
            world.count(strata.Node),
            if (mounted != null) "packed" else "loose",
            strata.scripting.describe(),
        });
        try stdout.flush();
        return;
    }

    var window: strata.platform.Window = strata.platform.Window.open(.{
        .title = "Strata",
        .width = options.width,
        .height = options.height,
    }) catch |err| {
        std.log.err("could not open a window: {s}", .{strata.platform.lastError()});
        return err;
    };
    defer window.close();

    var renderer: strata.render.gpu.Renderer = strata.render.gpu.Renderer.init(gpa, &window) catch |err| {
        std.log.err("could not start the renderer: {s} ({s})", .{
            @errorName(err),
            strata.platform.lastError(),
        });
        return err;
    };
    defer renderer.deinit();

    var draw_list: strata.render.DrawList = .empty;
    defer draw_list.deinit(gpa);


    // Centred on the origin, which is where a scene authored in the editor
    // viewport sits by default.
    var camera: strata.render.Camera2D = .{};
    const clear: strata.math.Color = .{ .r = 0.06, .g = 0.06, .b = 0.08, .a = 1 };

    try stdout.print("strata_runtime: {s} ({s}), {d} nodes, scripting: {s}\n", .{
        if (source_name.len > 0) source_name else "no scene",
        if (mounted != null) "packed" else "loose",
        world.count(strata.Node),
        strata.scripting.describe(),
    });
    try stdout.flush();

    var frame: u32 = 0;
    while (true) : (frame += 1) {
        const input = window.poll();
        if (input.quit or input.pressed(.escape)) break;

        // input -> systems -> flush -> refresh -> propagate -> render. Scripts
        // are a system, so they run before the flush and before transforms are
        // recomputed — a script that moves a node this frame is drawn there
        // this frame.
        stage.dt = input.dt;
        scripts.step(input.dt);
        try strata.app.step(stage);

        const viewport: strata.math.Vec2 = .{
            .x = @floatFromInt(input.width),
            .y = @floatFromInt(input.height),
        };
        try loadPendingTextures(gpa, init.io, &renderer, &world, &library, if (mounted) |*p| p else null);
        try draw_list.buildWith(gpa, &world, camera, viewport, renderer.textureSizes());

        const last = options.frames != 0 and frame + 1 >= options.frames;
        const capture: ?[*:0]const u8 = if (last) if (options.screenshot) |p| p.ptr else null else null;

        renderer.drawCapturing(&draw_list, viewport, clear, capture) catch |err| switch (err) {
            // A resize or a minimise can drop the swapchain for a frame; that
            // is not a reason to take the game down.
            error.SwapchainUnavailable => {},
            else => return err,
        };

        if (options.frames != 0 and frame + 1 >= options.frames) break;
    }
    _ = &camera;

    try stdout.print("strata_runtime: ran {d} frames\n", .{frame + 1});
    try stdout.flush();
}
