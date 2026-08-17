const std = @import("std");
const Io = std.Io;

const Strata = @import("Strata");

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    // Placeholder until there is an engine to run. The editor lands behind
    // `--editor` once the scene tree and inspector exist.
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--editor")) {
            try stdout.writeAll("strata: --editor is not implemented yet\n");
            try stdout.flush();
            return;
        }
    }

    var world: Strata.World = .init(arena);
    defer world.deinit();
    const e = try world.create();

    try stdout.print("strata: entity storage online ({f})\n", .{e});
    try stdout.flush();
}
