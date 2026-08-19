//! The editor window and its loop.
//!
//! dvui owns the OS window here, rather than the engine's `platform.zig`. Two
//! reasons: dvui's backend already does window, event pump and rendering as
//! one piece, and passing an `SDL_Window` across the boundary would not
//! typecheck anyway — the engine and dvui each translate SDL's headers into
//! their own distinct types.
//!
//! That split is deliberate and temporary. The runtime uses `platform.zig`;
//! the editor uses dvui; neither knows about the other. When Strata's own UI
//! nodes can host the editor, this file and `ui.zig` are what get replaced,
//! and the engine side is untouched.

const std = @import("std");
const Allocator = std.mem.Allocator;

const dvui = @import("dvui");
const strata = @import("Strata");

const document = @import("document.zig");
const layout_mod = @import("layout.zig");
const theme = @import("theme.zig");
const ui = @import("ui.zig");

const Document = document.Document;
const Editor = ui.Editor;

pub const Options = struct {
    io: std.Io,
    /// Stop after this many frames. 0 runs until the window is closed; a
    /// non-zero value is for smoke-testing without a person at the keyboard.
    frames: u32 = 0,
    width: f32 = 1280,
    height: f32 = 720,
    /// Write the resolved widget tree as JSON to this writer on the last
    /// frame. The editor has no person at the keyboard under test, so this is
    /// how its layout gets checked.
    dump_ui: ?*std.Io.Writer = null,
    /// Write the last frame to this path as a BMP. Same purpose as `dump_ui`:
    /// checking the editor without a person in front of it.
    screenshot: ?[]const u8 = null,
    /// Inject one Ctrl+Z. For checking that a scripted edit is a single undo
    /// entry rather than one per frame it took.
    scripted_undo: bool = false,
    /// Press Play once, so the launch path can be checked without a person
    /// clicking the button.
    scripted_play: bool = false,
    /// Scene file to open. Without one the editor starts on a bare root.
    open: ?[]const u8 = null,
    /// Drag the Nth visible tree row onto the Mth, as `.{ from, to }`. Injects
    /// the real press/motion/release sequence, so it exercises the gesture
    /// path rather than only the drop arithmetic the unit tests cover.
    scripted_drag: ?[2]u32 = null,
    /// Inject Ctrl+S, so the save path can be exercised without a person to
    /// click the button.
    scripted_save: bool = false,
    /// Drag between two raw physical points, for anything not addressed by
    /// row index — panel dividers, for instance.
    scripted_drag_px: ?[4]f32 = null,
};

pub fn run(gpa: Allocator, options: Options) !void {
    var world: strata.World = .init(gpa);
    defer world.deinit();
    var tree: strata.Hierarchy = .empty;
    defer tree.deinit(gpa);
    var commands: strata.CommandBuffer = .init(gpa);
    defer commands.deinit();

    var doc: Document = .init(gpa, &world, &tree, strata.scene.builtin_registry);
    // Undo of a deleted instance reloads it from the same place the editor
    // loaded it from, so the two have to agree on where scenes come from.
    const scene_sources: strata.scene.instance.DirSources = .{ .io = options.io, .dir = .cwd() };
    doc.sources = scene_sources.sources();
    defer doc.deinit();

    // A saved arrangement wins over the default; a missing or unreadable one
    // falls back rather than refusing to start.
    var layout = blk: {
        if (layout_mod.load(gpa, options.io, .cwd(), layout_mod.layout_file)) |maybe| {
            if (maybe) |saved| break :blk saved;
        } else |err| {
            std.log.warn("ignoring {s}: {s}", .{ layout_mod.layout_file, @errorName(err) });
        }
        break :blk try layout_mod.buildDefault(gpa);
    };
    defer layout.deinit();

    var editor: Editor = .init(gpa, options.io, &world, &tree, &doc, &layout);
    defer editor.deinit();

    // Before the scene loads, so a sprite's texture id resolves on the first
    // frame rather than after the file is touched again.
    {
        var seed: u64 = 0;
        options.io.random(std.mem.asBytes(&seed));
        var prng: std.Random.DefaultPrng = .init(seed);
        var rng = prng.random();
        editor.scanAssets("art", &rng);
    }

    // The loaded scene owns the strings its nodes borrow, so it has to outlive
    // the session. Edits move their own strings into the document's arena.
    var opened: ?strata.scene.Scene = null;
    defer if (opened) |*scene| scene.deinit(gpa);

    if (options.open) |path| {
        var diag: strata.scene.format.Diagnostic = .{};
        opened = strata.scene.loader.loadFile(
            gpa,
            options.io,
            &world,
            &tree,
            doc.reg,
            .cwd(),
            path,
            &diag,
        ) catch |err| {
            std.log.err("{s}:{d}:{d}: {s}", .{ path, diag.line, diag.column, diag.message() });
            return err;
        };
        editor.root = try doc.adopt(opened.?.root);
        editor.scene_path = path;
        try expandAll(&editor, editor.root);
        editor.log("opened {s}", .{path});
    } else {
        // A scene has to start somewhere, and an editor with no root has
        // nothing to hang Add Node off.
        editor.root = try doc.createNode(.none, .none, "Node2D", "Root");
    }
    editor.selected = editor.root;
    try editor.expand(editor.root);

    var backend = try dvui.backend.initWindow(.{
        .io = options.io,
        .allocator = gpa,
        .size = .{ .w = options.width, .h = options.height },
        .min_size = .{ .w = 640, .h = 400 },
        .vsync = true,
        .title = "Strata",
    });
    defer backend.deinit();

    var window_open = true;
    var win = try dvui.Window.init(@src(), gpa, backend.backend(), .{
        // Always dark, regardless of the system preference. The viewport shows
        // the game's own clear colour and that is dark; a light chrome around
        // it makes the viewport look like a hole rather than the subject.
        .theme = theme.strata,
        .open_flag = &window_open,
    });
    defer win.deinit();

    // Saved on the way out so the next session opens where this one left off.
    defer layout_mod.save(&layout, gpa, options.io, .cwd(), layout_mod.layout_file) catch |err| {
        std.log.warn("could not save {s}: {s}", .{ layout_mod.layout_file, @errorName(err) });
    };

    var interrupted = false;
    var frames: u32 = 0;

    while (window_open and !editor.quit) {
        const last_frame = options.frames != 0 and frames + 1 >= options.frames;
        // Arming has to happen before begin: capture covers the build phase of
        // the frame that follows.
        if (options.dump_ui != null and last_frame) dvui.debug.captureFrame();

        const nstime = win.beginWait(interrupted);
        try win.begin(nstime);
        _ = try backend.addAllEvents(&win);

        // Injected after the first frame, once rows have real rectangles.
        if (options.scripted_drag) |rows| {
            try scriptDrag(&win, &editor, rows[0], rows[1], frames);
        }
        // Late enough to land after a scripted drag has completed.
        if (options.scripted_drag_px) |p| {
            try replayDrag(&win, .{ .x = p[0], .y = p[1] }, .{ .x = p[2], .y = p[3] }, frames);
        }
        // Before the scripted save, so the saved file shows the undone state.
        if (options.scripted_undo and frames == 7) {
            _ = try win.addEventKey(.{ .code = .z, .action = .down, .mod = .lcontrol });
        }
        if (options.scripted_play and frames == 9) {
            ui.playScene(&editor);
        }
        if (options.scripted_save and frames == 8) {
            _ = try win.addEventKey(.{ .code = .s, .action = .down, .mod = .lcontrol });
        }

        // Redirects this frame's rendering into an offscreen texture. Backend
        // agnostic, unlike reading pixels back off the swapchain.
        var picture = if (options.screenshot != null and last_frame)
            dvui.Picture.start(dvui.windowRectPixels())
        else
            null;

        handleShortcuts(&editor);
        try ui.frame(&editor);
        applyPendingLayout(gpa, &editor, &layout);

        // The editor mutates through Document, which writes straight to the
        // world; the frame step is still what brings the depth index and world
        // transforms back into agreement with it.
        strata.app.step(.{
            .world = &world,
            .tree = &tree,
            .commands = &commands,
            .gpa = gpa,
        }) catch {};

        // The capture has to sit between rendering and presenting; `end` skips
        // the draw when `endRendering` has already run, then presents as usual.
        if (picture) |*p| {
            win.endRendering(.{});
            p.stop();
            savePicture(p, options.io, options.screenshot.?);
            p.deinit();
        }

        const end_micros = try win.end(.{});

        if (options.dump_ui) |writer| {
            if (last_frame) try dvui.debug.dumpFrame(writer, .{});
        }

        frames += 1;
        if (options.frames != 0 and frames >= options.frames) break;

        // dvui renders on demand, so the normal path blocks until something
        // happens. A frame-limited run has nobody to generate events, so it
        // spins instead of waiting forever.
        if (options.frames == 0) {
            const wait_micros = win.waitTime(end_micros);
            interrupted = try backend.waitEventTimeout(wait_micros);
        }
    }
}

/// Replays a drag across four frames: press, two motions (dvui needs movement
/// past a threshold before a press counts as a drag), then release.
fn scriptDrag(win: *dvui.Window, editor: *Editor, from: u32, to: u32, frame: u32) !void {
    if (editor.rows.items.len <= @max(from, to)) return;

    const source = editor.rows.items[from].rect;
    const target = editor.rows.items[to].rect;
    const start: dvui.Point.Physical = .{ .x = source.x + source.w * 0.5, .y = source.y + source.h * 0.5 };
    // Aim at the middle band, which is the "make it a child" zone.
    const end: dvui.Point.Physical = .{ .x = target.x + target.w * 0.5, .y = target.y + target.h * 0.5 };
    try replayDrag(win, start, end, frame);
}

fn replayDrag(win: *dvui.Window, start: dvui.Point.Physical, end: dvui.Point.Physical, frame: u32) !void {
    switch (frame) {
        2 => {
            _ = try win.addEventMouseMotion(.{ .pt = start });
            _ = try win.addEventMouseButton(.left, .press);
        },
        // Comfortably past dvui's 3-natural-pixel drag threshold, whatever the
        // display scale.
        3 => _ = try win.addEventMouseMotion(.{ .pt = .{ .x = start.x, .y = start.y + 40 } }),
        4 => _ = try win.addEventMouseMotion(.{ .pt = end }),
        5 => {
            _ = try win.addEventMouseMotion(.{ .pt = end });
            _ = try win.addEventMouseButton(.left, .release);
        },
        else => {},
    }
}

fn expandAll(editor: *Editor, id: document.NodeId) Allocator.Error!void {
    try editor.expand(id);
    const e = editor.doc.entityOf(id) orelse return;
    var child = (editor.world.get(strata.scene.Node, e) orelse return).first_child;
    while (child != .none) {
        try expandAll(editor, editor.doc.idOf(child));
        child = (editor.world.get(strata.scene.Node, child) orelse return).next_sibling;
    }
}

fn savePicture(picture: *dvui.Picture, io: std.Io, path: []const u8) void {
    var file = std.Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
        std.log.err("screenshot: could not create {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    picture.png(&writer.interface) catch |err| {
        std.log.err("screenshot: {s}", .{@errorName(err)});
        return;
    };
    writer.interface.flush() catch {};
}

fn applyPendingLayout(gpa: Allocator, editor: *Editor, layout: *dvui.DockingWidget.Layout.DockLayout) void {
    if (editor.pending_reset) {
        editor.pending_reset = false;
        editor.pending_show = null;
        if (layout_mod.buildDefault(gpa)) |fresh| {
            layout.deinit();
            layout.* = fresh;
        } else |err| {
            editor.log("could not reset the layout: {s}", .{@errorName(err)});
        }
        return;
    }

    if (editor.pending_show) |panel| {
        editor.pending_show = null;
        // Splitting the root gives the panel somewhere to land without
        // guessing which leaf the user wanted it beside.
        layout.splitLeaf(layout.root, .bottom, panel) catch |err| {
            editor.log("could not show {s}: {s}", .{ panel, @errorName(err) });
        };
    }
}

/// Ctrl/Cmd+Z and Ctrl/Cmd+Shift+Z, consumed before any widget sees them.
fn handleShortcuts(editor: *Editor) void {
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.evt) {
            .key => |k| k,
            else => continue,
        };
        if (key.action == .up) continue;

        // F5 takes no modifier, so it is checked before the modifier gate the
        // rest of the shortcuts sit behind.
        if (key.code == .f5) {
            event.handled = true;
            ui.playScene(editor);
            continue;
        }

        if (!(key.mod.control() or key.mod.command())) continue;

        switch (key.code) {
            .z => {
                event.handled = true;
                if (key.mod.shift()) {
                    editor.doc.redo() catch {};
                } else {
                    editor.doc.undo() catch {};
                }
                pruneSelection(editor);
            },
            .y => {
                event.handled = true;
                editor.doc.redo() catch {};
                pruneSelection(editor);
            },
            .s => {
                event.handled = true;
                ui.saveScene(editor);
            },
            else => {},
        }
    }
}

fn pruneSelection(editor: *Editor) void {
    if (editor.selected != .none and editor.doc.entityOf(editor.selected) == null) {
        editor.selected = if (editor.doc.entityOf(editor.root) != null) editor.root else .none;
    }
}
