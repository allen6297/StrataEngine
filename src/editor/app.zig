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
const ui = @import("ui.zig");

const Document = document.Document;
const Editor = ui.Editor;

pub const Options = struct {
    io: std.Io,
    environ_map: ?*std.process.Environ.Map = null,
    /// Stop after this many frames. 0 runs until the window is closed; a
    /// non-zero value is for smoke-testing without a person at the keyboard.
    frames: u32 = 0,
    width: f32 = 1280,
    height: f32 = 720,
    /// Write the resolved widget tree as JSON to this writer on the last
    /// frame. The editor has no person at the keyboard under test, so this is
    /// how its layout gets checked.
    dump_ui: ?*std.Io.Writer = null,
    /// Write frame `frames - 1` to this path as a BMP. Same purpose as
    /// `dump_ui`: checking the editor without a person in front of it.
    ///
    /// Reading pixels back after the present returns the previous buffer, so
    /// the capture happens one iteration later than the frame it shows.
    screenshot: ?[:0]const u8 = null,
    /// Scene file to open. Without one the editor starts on a bare root.
    open: ?[]const u8 = null,
    /// Drag the Nth visible tree row onto the Mth, as `.{ from, to }`. Injects
    /// the real press/motion/release sequence, so it exercises the gesture
    /// path rather than only the drop arithmetic the unit tests cover.
    scripted_drag: ?[2]u32 = null,
};

pub fn run(gpa: Allocator, options: Options) !void {
    var world: strata.World = .init(gpa);
    defer world.deinit();
    var tree: strata.Hierarchy = .empty;
    defer tree.deinit(gpa);
    var commands: strata.CommandBuffer = .init(gpa);
    defer commands.deinit();

    var doc: Document = .init(gpa, &world, &tree, strata.scene.builtin_registry);
    defer doc.deinit();

    var editor: Editor = .init(gpa, &world, &tree, &doc);
    defer editor.deinit();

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
        try expandAll(&editor, editor.root);
    } else {
        // A scene has to start somewhere, and an editor with no root has
        // nothing to hang Add Node off.
        editor.root = try doc.createNode(.none, .none, "Node2D", "Root");
    }
    editor.selected = editor.root;
    try editor.expand(editor.root);

    var backend = try dvui.backend.initWindow(.{
        .io = options.io,
        .environ_map = options.environ_map,
        .size = .{ .w = options.width, .h = options.height },
        .min_size = .{ .w = 640, .h = 400 },
        .vsync = true,
        .title = "Strata",
    });
    defer backend.deinit();

    var window_open = true;
    var win = try dvui.Window.init(@src(), gpa, backend.backend(), .{
        .theme = switch (backend.preferredColorScheme() orelse .dark) {
            .light => dvui.Theme.builtin.adwaita_light,
            .dark => dvui.Theme.builtin.adwaita_dark,
        },
        .open_flag = &window_open,
    });
    defer win.deinit();

    var interrupted = false;
    var frames: u32 = 0;
    // One extra iteration so the screenshot's read-back lands on the frame the
    // caller asked for rather than the one before it.
    const iterations = if (options.frames != 0 and options.screenshot != null)
        options.frames + 1
    else
        options.frames;

    while (window_open and !editor.quit) {
        const last_frame = iterations != 0 and frames + 1 >= iterations;
        // Arming has to happen before begin: capture covers the build phase of
        // the frame that follows.
        if (options.dump_ui != null and last_frame) dvui.debug.captureFrame();

        const nstime = win.beginWait(interrupted);
        try win.begin(nstime);
        try backend.addAllEvents(&win);

        // Injected after the first frame, once rows have real rectangles.
        if (options.scripted_drag) |rows| {
            try scriptDrag(&win, &editor, rows[0], rows[1], frames);
        }

        handleShortcuts(&editor);
        try ui.frame(&editor);

        // The editor mutates through Document, which writes straight to the
        // world; the frame step is still what brings the depth index and world
        // transforms back into agreement with it.
        strata.app.step(.{
            .world = &world,
            .tree = &tree,
            .commands = &commands,
            .gpa = gpa,
        }) catch {};

        const end_micros = try win.end(.{});

        if (options.dump_ui) |writer| {
            if (last_frame) try dvui.debug.dumpFrame(writer, .{});
        }
        if (options.screenshot) |path| {
            if (last_frame) saveScreenshot(&backend, path);
        }

        frames += 1;
        if (iterations != 0 and frames >= iterations) break;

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

fn saveScreenshot(backend: *dvui.backend, path: [:0]const u8) void {
    const c = dvui.backend.c;
    const surface = c.SDL_RenderReadPixels(backend.renderer, null) orelse {
        std.log.err("screenshot: SDL_RenderReadPixels failed", .{});
        return;
    };
    defer c.SDL_DestroySurface(surface);
    if (!c.SDL_SaveBMP(surface, path.ptr)) {
        std.log.err("screenshot: SDL_SaveBMP failed", .{});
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
            else => {},
        }
    }
}

fn pruneSelection(editor: *Editor) void {
    if (editor.selected != .none and editor.doc.entityOf(editor.selected) == null) {
        editor.selected = if (editor.doc.entityOf(editor.root) != null) editor.root else .none;
    }
}
