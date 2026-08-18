const std = @import("std");
const Io = std.Io;

const strata = @import("Strata");
const editor = @import("editor");

const Options = struct {
    editor: bool = false,
    /// Run this many frames then exit. For smoke-testing without a person at
    /// the keyboard; 0 means run until the window is closed.
    frames: u32 = 0,
    headless: bool = false,
    dump_ui: bool = false,
    screenshot: ?[]const u8 = null,
    open: ?[]const u8 = null,
    /// Export to this path instead of opening the editor.
    export_to: ?[]const u8 = null,
    sign: bool = true,
    bundle: bool = false,
    scripted_drag: ?[2]u32 = null,
    scripted_save: bool = false,
    scripted_undo: bool = false,
    scripted_play: bool = false,
    scripted_drag_px: ?[4]f32 = null,
};

pub fn main(init: std.process.Init) !void {
    const gpa: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);

    var options: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--editor")) {
            options.editor = true;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            options.headless = true;
        } else if (std.mem.eql(u8, arg, "--dump-ui")) {
            options.dump_ui = true;
        } else if (std.mem.eql(u8, arg, "--screenshot")) {
            i += 1;
            if (i == args.len) return error.MissingScreenshotPath;
            options.screenshot = try gpa.dupe(u8, args[i]);
        } else if (std.mem.eql(u8, arg, "--frames")) {
            i += 1;
            if (i == args.len) return error.MissingFrameCount;
            options.frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--drag")) {
            i += 1;
            if (i + 1 >= args.len) return error.MissingDragRows;
            options.scripted_drag = .{
                try std.fmt.parseInt(u32, args[i], 10),
                try std.fmt.parseInt(u32, args[i + 1], 10),
            };
            i += 1;
        } else if (std.mem.eql(u8, arg, "--drag-px")) {
            if (i + 4 >= args.len) return error.MissingDragPoints;
            var pts: [4]f32 = undefined;
            for (&pts) |*v| {
                i += 1;
                v.* = try std.fmt.parseFloat(f32, args[i]);
            }
            options.scripted_drag_px = pts;
        } else if (std.mem.eql(u8, arg, "--save-now")) {
            options.scripted_save = true;
        } else if (std.mem.eql(u8, arg, "--undo-now")) {
            options.scripted_undo = true;
        } else if (std.mem.eql(u8, arg, "--play-now")) {
            options.scripted_play = true;
        } else if (std.mem.eql(u8, arg, "--bundle")) {
            options.bundle = true;
        } else if (std.mem.eql(u8, arg, "--no-sign")) {
            options.sign = false;
        } else if (std.mem.eql(u8, arg, "--export")) {
            i += 1;
            if (i == args.len) return error.MissingExportPath;
            options.export_to = args[i];
        } else if (std.mem.eql(u8, arg, "--open")) {
            i += 1;
            if (i == args.len) return error.MissingScenePath;
            options.open = args[i];
        } else {
            std.log.err("unknown argument '{s}'", .{arg});
            return error.BadUsage;
        }
    }

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    if (options.export_to) |out_path| {
        const scene = options.open orelse {
            std.log.err("--export needs --open <scene> to say what the game boots into", .{});
            return error.BadUsage;
        };
        const report = editor.exporter.run(gpa, init.io, .{
            .scenes = &.{scene},
            .output_path = out_path,
            .sign = options.sign,
            .format = if (options.bundle) .macos_bundle else .single_file,
        }) catch |err| {
            std.log.err("export failed: {s}", .{@errorName(err)});
            return err;
        };
        try stdout.print("exported {s}: {d} entries, {d} bytes{s}\n", .{
            out_path,
            report.entries,
            report.bytes_written,
            if (report.signed) ", signed" else "",
        });
        if (report.sign_refused) {
            try stdout.writeAll(
                \\warning: codesign refused the appended binary, so it is unsigned.
                \\  It still runs locally. For distribution on macOS, ship the pack as
                \\  a game.pck beside the executable inside a .app bundle instead.
                \\
            );
        }
        try stdout.flush();
        return;
    }

    if (options.editor) {
        try editor.app.run(gpa, .{
            .io = init.io,
            .frames = options.frames,
            .dump_ui = if (options.dump_ui) stdout else null,
            .screenshot = options.screenshot,
            .open = options.open,
            .scripted_drag = options.scripted_drag,
            .scripted_save = options.scripted_save,
            .scripted_undo = options.scripted_undo,
            .scripted_play = options.scripted_play,
            .scripted_drag_px = options.scripted_drag_px,
        });
        if (options.dump_ui) try stdout.flush();
        return;
    }

    var world: strata.World = .init(gpa);
    defer world.deinit();
    var tree: strata.Hierarchy = .empty;
    defer tree.deinit(gpa);
    var commands: strata.CommandBuffer = .init(gpa);
    defer commands.deinit();

    const stage: strata.app.Stage = .{
        .world = &world,
        .tree = &tree,
        .commands = &commands,
        .gpa = gpa,
    };

    if (options.headless) {
        var frame: u32 = 0;
        while (options.frames == 0 or frame < options.frames) : (frame += 1) {
            try strata.app.step(stage);
        }
        try stdout.print("strata: ran {d} headless frames (scripting: {s})\n", .{
            frame,
            if (strata.scripting.available) "RoseGold" else "unavailable",
        });
        try stdout.flush();
        return;
    }

    var window: strata.platform.Window = strata.platform.Window.open(.{}) catch |err| {
        std.log.err("could not open a window: {s}", .{strata.platform.lastError()});
        return err;
    };
    defer window.close();

    try stdout.print("strata: window open, SDL {d}\n", .{strata.platform.c.SDL_GetVersion()});
    try stdout.flush();

    var frame: u32 = 0;
    while (true) : (frame += 1) {
        const input = window.poll();
        if (input.quit) break;
        if (input.pressed(.escape)) break;

        // input -> systems -> flush -> refresh -> propagate. Systems and
        // rendering are the two ends still missing.
        try strata.app.step(stage);

        if (options.frames != 0 and frame + 1 >= options.frames) break;
    }

    try stdout.print("strata: ran {d} frames\n", .{frame + 1});
    try stdout.flush();
}
