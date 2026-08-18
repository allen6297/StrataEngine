//! Marking where one scene was instanced inside another.
//!
//! Handled directly by the loader and saver rather than registered as a
//! component, for the same reason `Name` is: it is written as an attribute in
//! the section header (`instance="..."`), not as a `component/field` line, so
//! putting it through the registry would mean two ways to say the same thing
//! and a scene file that could disagree with itself.

const std = @import("std");

/// Present on the root of an instanced subtree, and nowhere else.
///
/// The saver uses it twice: to know a node should be written as an `instance=`
/// header rather than a `type=` one, and to know which source scene the
/// subtree's values should be diffed against so only overrides are written.
pub const InstanceOf = struct {
    /// The scene file this subtree came from, exactly as written in the
    /// instancing scene. Kept verbatim rather than resolved to an absolute
    /// path, because that string is what gets written back out and what the
    /// pack is keyed by.
    source: []const u8 = "",
};

/// Where the loader finds a scene it has been asked to instance.
///
/// The runtime reads from a mounted pack and the editor from disk, which is
/// the same split `script.Sources` handles. The allocator is the loading
/// scene's arena, so a provider that already holds the bytes — the pack —
/// can return them borrowed and one that has to read a file has somewhere to
/// put them without inventing a lifetime.
pub const Sources = struct {
    ctx: ?*anyopaque = null,
    read: *const fn (
        ctx: ?*anyopaque,
        a: std.mem.Allocator,
        path: []const u8,
    ) std.mem.Allocator.Error!?[]const u8,

    /// Instancing is unavailable. Any `instance=` is then a load error rather
    /// than a silently empty node.
    pub const none: Sources = .{ .read = readNothing };

    fn readNothing(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?[]const u8 {
        _ = ctx;
        _ = a;
        _ = path;
        return null;
    }
};

/// Serves scenes from a directory. What the editor and a loose runtime use.
///
/// Read into the caller's allocator, which is the loading scene's arena, so
/// the text lives exactly as long as the load that asked for it.
pub const DirSources = struct {
    io: std.Io,
    dir: std.Io.Dir,
    /// Largest scene this will read. Mirrors the loader's own bound so a
    /// corrupt path cannot ask for an unbounded allocation.
    max_bytes: usize = 64 * 1024 * 1024,

    pub fn sources(self: *const DirSources) Sources {
        return .{ .ctx = @constCast(self), .read = read };
    }

    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?[]const u8 {
        const self: *const DirSources = @ptrCast(@alignCast(ctx.?));
        // A missing or unreadable file is "no such scene"; the loader turns
        // that into a diagnostic naming the path, which is more use than an
        // errno here would be.
        return self.dir.readFileAlloc(self.io, path, a, .limited(self.max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
};

/// How deep instancing may nest.
///
/// A cycle is caught exactly by the source stack, so this is only a backstop
/// against a legitimately absurd tree — and a bound on the recursion, which
/// matters because loading is recursive and the stack is not ours.
pub const max_depth = 16;
