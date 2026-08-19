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
    /// Print every contact that begins. Verifying a sensor by looking at a
    /// screenshot is not verifying it.
    log_contacts: bool = false,

    /// Pin the pointer here instead of reading the real mouse, so a run that
    /// nobody is watching can still be over a button. Same shape as `--hold`
    /// for the keyboard, and the same reason: a screenshot of a hover state is
    /// otherwise at the mercy of where the mouse was left.
    pointer: ?strata.math.Vec2 = null,
    /// Frame range to hold the left button down for, inclusive.
    press_from: u32 = 0,
    press_to: u32 = 0,
    /// Print a line whenever a button is clicked. A pressed-looking screenshot
    /// is not proof that the click ever completed.
    log_clicks: bool = false,
};

/// Owns the fonts and their atlases, one atlas per pixel size.
///
/// Sizes are discovered from the scene rather than configured: a label asks
/// for 24px and gets an atlas at 24px, built on first use. Rounding to whole
/// pixels keeps a scene that animates a size from building an atlas per frame.
const FontCache = struct {
    const Entry = struct {
        size: u16,
        atlas: strata.text.Atlas,
        /// Glyph count at the last upload, so an unchanged atlas is not sent
        /// to the GPU every frame.
        uploaded: usize = 0,
    };

    gpa: std.mem.Allocator,
    font: ?strata.text.Font = null,
    /// Owned; the font borrows these bytes for its lifetime.
    bytes: ?[]u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    /// The next synthetic texture id to hand an atlas. High so it cannot
    /// collide with a minted asset id, which is random across the whole range
    /// but astronomically unlikely to land here.
    next_id: u64 = 0xffff_ffff_0000_0000,

    fn deinit(self: *FontCache) void {
        for (self.entries.items) |*entry| entry.atlas.deinit();
        self.entries.deinit(self.gpa);
        if (self.font) |*f| f.close();
        if (self.bytes) |b| self.gpa.free(b);
    }

    /// Loads the first font that opens. A game ships its own eventually; until
    /// then the system's is what lets text work at all.
    fn open(self: *FontCache, io: std.Io) void {
        const candidates = [_][]const u8{
            "art/font.ttf",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Helvetica.ttc",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        };
        for (candidates) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(32 << 20)) catch continue;
            const font = strata.text.Font.open(bytes) catch {
                self.gpa.free(bytes);
                continue;
            };
            self.bytes = bytes;
            self.font = font;
            return;
        }
    }

    fn fonts(self: *FontCache) strata.render.Fonts {
        return .{ .ctx = self, .atlas = lookup };
    }

    fn lookup(ctx: ?*anyopaque, size: f32) ?*strata.text.Atlas {
        const self: *FontCache = @ptrCast(@alignCast(ctx.?));
        const font = if (self.font) |*f| f else return null;

        const rounded: u16 = @intFromFloat(std.math.clamp(@round(size), 4, 256));
        for (self.entries.items) |*entry| {
            if (entry.size == rounded) return &entry.atlas;
        }

        // Atlas side scales with the glyph size, so large text does not run
        // out of room and small text does not waste memory.
        const side: u16 = @max(256, rounded * 16);
        const atlas = strata.text.Atlas.init(
            self.gpa,
            font,
            @floatFromInt(rounded),
            @enumFromInt(self.next_id),
            side,
        ) catch return null;

        self.entries.append(self.gpa, .{ .size = rounded, .atlas = atlas }) catch {
            var owned = atlas;
            owned.deinit();
            return null;
        };
        self.next_id += 1;
        return &self.entries.items[self.entries.items.len - 1].atlas;
    }
};

/// Prints contacts by node name, which is the only form a person can check.
/// Names every button clicked this frame.
///
/// A screenshot can show a button looking pressed; only this says the release
/// landed and the click actually completed.
fn reportClicks(out: *std.Io.Writer, world: *strata.World, frame: u32) !void {
    const pool = world.pool(strata.ui.Button) orelse return;
    for (pool.entities(), pool.values()) |e, button| {
        if (!button.clicked) continue;
        try out.print("frame {d}: clicked {s}\n", .{ frame, nameOf(world, e) });
        try out.flush();
    }
}

fn reportContacts(
    out: *std.Io.Writer,
    world: *strata.World,
    server: *strata.physics.Server2D,
    frame: u32,
) !void {
    for (server.began.items) |contact| {
        try out.print("frame {d}: {s} {s} {s}\n", .{
            frame,
            nameOf(world, contact.a),
            if (contact.sensor) "entered" else "hit",
            nameOf(world, contact.b),
        });
    }
    for (server.ended.items) |contact| {
        if (!contact.sensor) continue;
        try out.print("frame {d}: {s} left {s}\n", .{
            frame,
            nameOf(world, contact.b),
            nameOf(world, contact.a),
        });
    }
    try out.flush();
}

fn nameOf(world: *strata.World, e: strata.Entity) []const u8 {
    if (e == .none) return "(gone)";
    return if (world.get(strata.scene.Name, e)) |n| n.text else "(unnamed)";
}

/// Uploads any atlas whose contents changed since the last frame.
///
/// Re-uploaded rather than updated in place: an atlas grows only when new
/// glyphs appear, which in practice is the first few frames and then never.
fn uploadAtlases(
    gpa: std.mem.Allocator,
    renderer: *strata.render.gpu.Renderer,
    cache: *FontCache,
) !void {
    for (cache.entries.items) |*entry| {
        const count = entry.atlas.glyphs.count();
        if (count == entry.uploaded) continue;

        const pixels = try entry.atlas.rgba(gpa);
        defer gpa.free(pixels);

        renderer.uploadTexture(entry.atlas.texture, entry.atlas.width, entry.atlas.height, pixels) catch continue;
        entry.uploaded = count;
    }
}

fn playingCount(mixer: *const strata.audio.Mixer) usize {
    var n: usize = 0;
    for (mixer.voices.items, 0..) |_, i| {
        if (mixer.isPlaying(@intCast(i + 1))) n += 1;
    }
    return n;
}

/// Reads any sound a player references that the mixer has not seen.
///
/// Same shape as the texture loader and for the same reason: driven by what
/// the scene actually uses, so an unused asset costs nothing.
fn loadPendingSounds(
    gpa: std.mem.Allocator,
    io: std.Io,
    mixer: *strata.audio.Mixer,
    world: *strata.World,
    library: *strata.assets.Library,
    mounted: ?*strata.pack.Pack,
) void {
    const pool = world.pool(strata.audio.AudioStreamPlayer) orelse return;

    for (pool.values()) |player| {
        if (player.stream == .none) continue;
        if (mixer.sounds.contains(player.stream) or mixer.failed.contains(player.stream)) continue;

        const bytes = assetBytes(gpa, io, player.stream, library, mounted) orelse {
            mixer.failed.put(gpa, player.stream, {}) catch {};
            continue;
        };

        mixer.load(player.stream, bytes) catch |err| {
            mixer.failed.put(gpa, player.stream, {}) catch {};
            std.log.err("sound {f}: {s}", .{ player.stream, @errorName(err) });
        };
    }
}

/// The bytes behind an asset id, from the pack when packed and from the
/// project directory when loose.
fn assetBytes(
    gpa: std.mem.Allocator,
    io: std.Io,
    id: strata.assets.AssetId,
    library: *strata.assets.Library,
    mounted: ?*strata.pack.Pack,
) ?[]const u8 {
    if (mounted) |p| {
        var hex: [17]u8 = undefined;
        var w: std.Io.Writer = .fixed(&hex);
        id.format(&w) catch return null;
        return p.get(w.buffered());
    }
    const asset = library.find(id) orelse return null;
    return std.Io.Dir.cwd().readFileAlloc(io, asset.path, gpa, .limited(64 << 20)) catch null;
}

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
    // Every component that names a texture, not just Sprite2D. Missing one
    // here does not fail loudly: the texture is never uploaded, the size
    // lookup returns nothing, and the sprite is silently skipped.
    if (world.pool(strata.render.Sprite2D)) |pool| {
        for (pool.values()) |sprite| {
            loadTexture(gpa, io, renderer, library, mounted, sprite.texture);
        }
    }
    if (world.pool(strata.render.AnimatedSprite2D)) |pool| {
        for (pool.values()) |sprite| {
            loadTexture(gpa, io, renderer, library, mounted, sprite.texture);
        }
    }
    if (world.pool(strata.tilemap.TileMap)) |pool| {
        for (pool.values()) |map| {
            loadTexture(gpa, io, renderer, library, mounted, map.texture);
        }
    }
    if (world.pool(strata.ui.TextureRect)) |pool| {
        for (pool.values()) |picture| {
            loadTexture(gpa, io, renderer, library, mounted, picture.texture);
        }
    }
}

/// Uploads one texture, if it is not already up and has not already failed.
fn loadTexture(
    gpa: std.mem.Allocator,
    io: std.Io,
    renderer: *strata.render.gpu.Renderer,
    library: *strata.assets.Library,
    mounted: ?*strata.pack.Pack,
    id: strata.assets.AssetId,
) void {
    if (id == .none) return;
    if (renderer.textures.contains(id) or renderer.failed.contains(id)) return;

    const bytes = assetBytes(gpa, io, id, library, mounted) orelse return;

    renderer.loadTexture(id, bytes) catch |err| {
        std.log.err("texture {f}: {s} ({s})", .{
            id,
            @errorName(err),
            strata.assets.image.lastError(),
        });
    };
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

/// Holds named actions down over a frame range, so a scene can be driven
/// without a person at the keyboard.
///
/// Plugged in through `input.Keyboard`, which is the same seam the tests use.
/// Verifying a character controller by hand is not verification.
const ScriptedKeyboard = struct {
    const Hold = struct {
        key: []const u8,
        from: u32,
        to: u32,
    };

    holds: []const Hold,
    frame: u32 = 0,

    fn keyboard(self: *ScriptedKeyboard) strata.input.Keyboard {
        return .{ .ctx = self, .isDown = isDown };
    }

    fn isDown(ctx: ?*anyopaque, key: [:0]const u8) bool {
        const self: *ScriptedKeyboard = @ptrCast(@alignCast(ctx.?));
        for (self.holds) |hold| {
            if (!std.mem.eql(u8, hold.key, key)) continue;
            if (self.frame >= hold.from and self.frame < hold.to) return true;
        }
        return false;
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
    var holds: std.ArrayList(ScriptedKeyboard.Hold) = .empty;
    defer holds.deinit(gpa);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--frames")) {
            i += 1;
            if (i == args.len) return error.MissingFrameCount;
            options.frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--hold")) {
            // key:from:to — the key SDL's name for it, the range in frames.
            i += 1;
            if (i == args.len) return error.MissingHold;
            var parts = std.mem.splitScalar(u8, args[i], ':');
            const key = parts.next() orelse return error.BadHold;
            const from = parts.next() orelse return error.BadHold;
            const to = parts.next() orelse return error.BadHold;
            try holds.append(gpa, .{
                .key = key,
                .from = try std.fmt.parseInt(u32, from, 10),
                .to = try std.fmt.parseInt(u32, to, 10),
            });
        } else if (std.mem.eql(u8, arg, "--pointer")) {
            // x:y, in the same pixels the UI is laid out in.
            i += 1;
            if (i == args.len) return error.MissingPointer;
            var parts = std.mem.splitScalar(u8, args[i], ':');
            const x = parts.next() orelse return error.BadPointer;
            const y = parts.next() orelse return error.BadPointer;
            options.pointer = .init(
                try std.fmt.parseFloat(f32, x),
                try std.fmt.parseFloat(f32, y),
            );
        } else if (std.mem.eql(u8, arg, "--press")) {
            // from:to, the range in frames, matching --hold.
            i += 1;
            if (i == args.len) return error.MissingPress;
            var parts = std.mem.splitScalar(u8, args[i], ':');
            const from = parts.next() orelse return error.BadPress;
            const to = parts.next() orelse return error.BadPress;
            options.press_from = try std.fmt.parseInt(u32, from, 10);
            options.press_to = try std.fmt.parseInt(u32, to, 10);
        } else if (std.mem.eql(u8, arg, "--log-clicks")) {
            options.log_clicks = true;
        } else if (std.mem.eql(u8, arg, "--log-contacts")) {
            options.log_contacts = true;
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
    physics.collectContacts(gpa);

    // A run with no device gets a mixer that accepts everything and plays
    // nothing, so the code path is the same headless or not. The device is
    // opened after the window, because closing the window calls SDL_Quit and
    // that frees every audio stream underneath us.
    var mixer: strata.audio.Mixer = .init(gpa);
    defer mixer.deinit();
    var clock: strata.app.Clock = .{};

    // Named actions, so a scene responds to "jump" rather than to a keycode.
    var actions: strata.input.Map = try .withDefaults(gpa);
    defer actions.deinit();

    var scripted: ScriptedKeyboard = .{ .holds = holds.items };
    if (holds.items.len != 0) actions.keyboard = scripted.keyboard();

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
            // With no scripted input there is no keyboard headlessly, so
            // actions poll to nothing and the character stands still. Physics
            // still runs, which is what a headless frame is for.
            scripted.frame = frame;
            actions.poll();
            strata.character.step(&world, &physics, &actions, stage.dt);
            strata.animation.step(&world, stage.dt);
            loadPendingSounds(gpa, init.io, &mixer, &world, &library, if (mounted) |*p| p else null);
            strata.audio.step(&world, &mixer);
            scripts.step(stage.dt);
            try strata.app.step(stage);
            if (options.log_contacts) try reportContacts(stdout, &world, &physics, frame);
        }
        try stdout.print("strata_runtime: {d} headless frames, {d} nodes, {s}, scripting: {s}\n", .{
            frame,
            world.count(strata.Node),
            if (mounted != null) "packed" else "loose",
            strata.scripting.describe(),
        });
        try stdout.print("  audio: device {s}, {d} sound(s) loaded, {d} voice(s), {d} playing\n", .{
            if (mixer.isOpen()) "open" else "silent",
            mixer.sounds.count(),
            mixer.voices.items.len,
            playingCount(&mixer),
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

    // After the window, so this teardown runs before SDL_Quit does.
    mixer.open();
    defer mixer.silence();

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

    var draw_list_3d: strata.render3d.DrawList3D = .empty;
    defer draw_list_3d.deinit(gpa);

    // Rebuilt each frame; kept out here so the paint order it resolves does
    // not reallocate every time the window is drawn.
    var ui_layout: strata.ui.Layout = .empty;
    defer ui_layout.deinit(gpa);

    // Which button took the current press, and what the pointer did last
    // frame. Out here because a press and its release are different frames.
    var ui_interaction: strata.ui.Interaction = .idle;

    var font_cache: FontCache = .{ .gpa = gpa };
    defer font_cache.deinit();
    font_cache.open(init.io);


    // Centred on the origin, which is where a scene authored in the editor
    // viewport sits by default.
    var camera: strata.render.Camera2D = .{};
    // Where a scene with meshes but no Camera3D is viewed from. Far enough
    // back to see a few units of scene, which beats being inside the geometry.
    const camera3d: strata.render3d.Camera3D = .{ .position = .init(6, 5, 9), .target = .zero };
    const clear: strata.math.Color = .{ .r = 0.06, .g = 0.06, .b = 0.08, .a = 1 };

    try stdout.print("strata_runtime: {s} ({s}), {d} nodes, scripting: {s}\n", .{
        if (source_name.len > 0) source_name else "no scene",
        if (mounted != null) "packed" else "loose",
        world.count(strata.Node),
        strata.scripting.describe(),
    });
    try stdout.print("strata_runtime: audio device {s}\n", .{
        if (mixer.isOpen()) "open" else "silent",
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
        scripted.frame = frame;
        actions.poll();

        // UI first, and against the rectangles the previous frame left behind:
        // the user clicked what was on the screen, not what is about to be.
        // Being ahead of the scripts is what lets one read `clicked` in the
        // same frame the click happened.
        const scripted_press = options.press_to != 0 and
            frame >= options.press_from and frame <= options.press_to;
        ui_interaction.update(&world, &ui_layout, .{
            .position = options.pointer orelse input.mouse,
            .down = if (options.pointer != null) scripted_press else input.mouse_down,
        });
        if (options.log_clicks) try reportClicks(stdout, &world, frame);

        strata.character.step(&world, &physics, &actions, input.dt);
        // Frame time, not the physics tick: animation is a picture, and
        // running it at the fixed rate stutters whenever the two disagree.
        strata.animation.step(&world, input.dt);
        loadPendingSounds(gpa, init.io, &mixer, &world, &library, if (mounted) |*p| p else null);
        strata.audio.step(&world, &mixer);
        scripts.step(input.dt);
        try strata.app.step(stage);
        if (options.log_contacts) try reportContacts(stdout, &world, &physics, frame);

        const viewport: strata.math.Vec2 = .{
            .x = @floatFromInt(input.width),
            .y = @floatFromInt(input.height),
        };
        // A scene with a Camera2D node says where to look; one without keeps
        // the default view, so a scene is never invisible for want of a camera.
        const view = strata.render.activeCamera(&world) orelse camera;

        // 3D first, then 2D on top of it. A scene with no meshes builds an
        // empty list and the pass is skipped entirely, so 2D-only games pay
        // nothing for this.
        const view3d = strata.render3d.activeCamera(&world) orelse camera3d;
        try draw_list_3d.build(gpa, &world, view3d, viewport);
        renderer.setScene3D(&draw_list_3d, view3d);

        try loadPendingTextures(gpa, init.io, &renderer, &world, &library, if (mounted) |*p| p else null);
        try draw_list.buildAll(gpa, &world, view, viewport, renderer.textureSizes(), font_cache.fonts());

        // The UI layer, over the scene and untouched by the camera. Layout is
        // not part of `app.step` because it needs the viewport, and `step` is
        // deliberately free of anything screen-shaped so it can run headless.
        try ui_layout.build(gpa, &tree, &world, viewport);
        try draw_list.buildUI(gpa, &world, &ui_layout, viewport, renderer.textureSizes(), font_cache.fonts());

        // After the build, because laying out text is what rasterises the
        // glyphs an atlas needs to contain before it is uploaded.
        try uploadAtlases(gpa, &renderer, &font_cache);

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
    try stdout.print("strata_runtime: audio {d} sound(s), {d} voice(s), {d} still playing\n", .{
        mixer.sounds.count(),
        mixer.voices.items.len,
        playingCount(&mixer),
    });
    try stdout.flush();
}
