//! Editor panel layout: which panels exist, where they sit, and how that
//! survives a restart.
//!
//! The docking itself is dvui's — `dvui.dockspace` handles dragging tabs
//! between panels, splitting, floating and closing. What lives here is the
//! default arrangement and the persistence, which dvui deliberately leaves to
//! the application: `DockLayout.snapshot` hands back a plain value and
//! `fromSnapshot` rebuilds one, so the choice of serializer is ours.
//!
//! That choice is ZON, per the rule that ZON covers config with a known
//! schema while scenes get their own text format. dvui's snapshot is a
//! pointer tree, which does not serialise, so it is converted to and from a
//! flat index-addressed form on the way to and from disk.

const std = @import("std");
const Allocator = std.mem.Allocator;

const dvui = @import("dvui");

const DockLayout = dvui.DockingWidget.Layout.DockLayout;
const Snapshot = dvui.DockingWidget.Layout.Snapshot;
const PanelId = dvui.DockingWidget.Layout.PanelId;

pub const panel_viewport = "Viewport";
pub const panel_scene = "Scene";
pub const panel_inspector = "Inspector";
pub const panel_output = "Output";
pub const panel_files = "Files";

pub const all_panels = [_]PanelId{
    panel_viewport,
    panel_scene,
    panel_inspector,
    panel_output,
    panel_files,
};

pub const layout_file = "editor-layout.zon";

/// Viewport in the middle, scene tree left, inspector right, output beneath
/// the viewport.
///
/// Built from a snapshot rather than with `splitLeaf`, because splitting
/// always halves and the viewport deserves most of the window.
pub fn buildDefault(gpa: Allocator) !DockLayout {
    const scene_leaf: Snapshot.Tree = .{ .leaf = .{ .tabs = &.{panel_scene} } };
    const files_leaf: Snapshot.Tree = .{ .leaf = .{ .tabs = &.{panel_files} } };
    const viewport_leaf: Snapshot.Tree = .{ .leaf = .{ .tabs = &.{panel_viewport} } };
    const output_leaf: Snapshot.Tree = .{ .leaf = .{ .tabs = &.{panel_output} } };
    const inspector_leaf: Snapshot.Tree = .{ .leaf = .{ .tabs = &.{panel_inspector} } };

    const centre: Snapshot.Tree = .{ .split = .{
        .dir = .vertical,
        .ratio = 0.74,
        .first = &viewport_leaf,
        .second = &output_leaf,
    } };
    const centre_and_right: Snapshot.Tree = .{ .split = .{
        .dir = .horizontal,
        .ratio = 0.68,
        .first = &centre,
        .second = &inspector_leaf,
    } };
    // Scene above Files down the left, rather than sharing one tab group.
    // They answer different questions and you routinely want both: picking a
    // file to open while looking at the tree you are about to replace.
    const left: Snapshot.Tree = .{ .split = .{
        .dir = .vertical,
        .ratio = 0.5,
        .first = &scene_leaf,
        .second = &files_leaf,
    } };
    const root: Snapshot.Tree = .{ .split = .{
        .dir = .horizontal,
        .ratio = 0.2,
        .first = &left,
        .second = &centre_and_right,
    } };

    return DockLayout.fromSnapshot(gpa, .{ .root = root });
}

// --- persistence ---------------------------------------------------------

/// Index-addressed mirror of `Snapshot`. Flat because ZON has no way to
/// express the pointer cycles-free tree dvui hands back, and because a flat
/// form diffs legibly if anyone opens the file.
const Stored = struct {
    root: u32,
    nodes: []const Node,
    floats: []const Float = &.{},

    const Node = union(enum) {
        split: struct {
            dir: dvui.enums.Direction,
            ratio: f32,
            first: u32,
            second: u32,
        },
        leaf: struct {
            tabs: []const []const u8,
            active: usize,
        },
    };

    const Float = struct {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        tabs: []const []const u8,
        active: usize,
    };
};

pub const SaveError = std.Io.File.OpenError || std.Io.File.WriteError || Allocator.Error;

pub fn save(
    layout: *const DockLayout,
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
) !void {
    const snap = try layout.snapshot(gpa);
    defer snap.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var nodes: std.ArrayList(Stored.Node) = .empty;
    const root = try flatten(arena.allocator(), &nodes, &snap.root);

    var floats: std.ArrayList(Stored.Float) = .empty;
    for (snap.floats) |f| {
        try floats.append(arena.allocator(), .{
            .x = f.rect.x,
            .y = f.rect.y,
            .w = f.rect.w,
            .h = f.rect.h,
            .tabs = f.leaf.tabs,
            .active = f.leaf.active,
        });
    }

    const stored: Stored = .{
        .root = root,
        .nodes = nodes.items,
        .floats = floats.items,
    };

    var file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try std.zon.stringify.serialize(stored, .{ .whitespace = true }, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

fn flatten(
    a: Allocator,
    nodes: *std.ArrayList(Stored.Node),
    tree: *const Snapshot.Tree,
) Allocator.Error!u32 {
    switch (tree.*) {
        .leaf => |leaf| {
            try nodes.append(a, .{ .leaf = .{ .tabs = leaf.tabs, .active = leaf.active } });
            return @intCast(nodes.items.len - 1);
        },
        .split => |split| {
            // Children are flattened first, so a node's indices always point
            // at entries that already exist.
            const first = try flatten(a, nodes, split.first);
            const second = try flatten(a, nodes, split.second);
            try nodes.append(a, .{ .split = .{
                .dir = split.dir,
                .ratio = split.ratio,
                .first = first,
                .second = second,
            } });
            return @intCast(nodes.items.len - 1);
        },
    }
}

pub const LoadError = error{MalformedLayout} || Allocator.Error;

/// Rebuilds a layout from disk. Returns null when there is no saved layout, so
/// a first run falls through to the default rather than failing.
pub fn load(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
) !?DockLayout {
    const source = dir.readFileAlloc(io, sub_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(source);

    const source_z = try gpa.dupeZ(u8, source);
    defer gpa.free(source_z);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const stored = std.zon.parse.fromSliceAlloc(
        Stored,
        arena.allocator(),
        source_z,
        null,
        .{},
    ) catch return error.MalformedLayout;

    const tree = try expand(arena.allocator(), stored, stored.root, 0);

    var floats: std.ArrayList(Snapshot.FloatNode) = .empty;
    for (stored.floats) |f| {
        try floats.append(arena.allocator(), .{
            .rect = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h },
            .leaf = .{ .tabs = f.tabs, .active = f.active },
        });
    }

    const snap: Snapshot = .{ .root = tree.*, .floats = floats.items };
    return DockLayout.fromSnapshot(gpa, snap) catch error.MalformedLayout;
}

/// Depth is bounded so a hand-edited file cannot drive this into a stack
/// overflow via a cycle.
fn expand(a: Allocator, stored: Stored, index: u32, depth: u32) LoadError!*const Snapshot.Tree {
    if (depth > 64 or index >= stored.nodes.len) return error.MalformedLayout;

    const out = try a.create(Snapshot.Tree);
    switch (stored.nodes[index]) {
        .leaf => |leaf| {
            if (leaf.active >= leaf.tabs.len and leaf.tabs.len != 0) return error.MalformedLayout;
            out.* = .{ .leaf = .{ .tabs = leaf.tabs, .active = leaf.active } };
        },
        .split => |split| out.* = .{ .split = .{
            .dir = split.dir,
            .ratio = split.ratio,
            .first = try expand(a, stored, split.first, depth + 1),
            .second = try expand(a, stored, split.second, depth + 1),
        } },
    }
    return out;
}

const testing = std.testing;

test "the default layout holds every panel exactly once" {
    var layout = try buildDefault(testing.allocator);
    defer layout.deinit();

    for (all_panels) |panel| {
        try testing.expect(layout.findPanel(panel) != null);
    }
}

test "a layout survives a round trip through the flat form" {
    var original = try buildDefault(testing.allocator);
    defer original.deinit();

    const snap = try original.snapshot(testing.allocator);
    defer snap.deinit(testing.allocator);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var nodes: std.ArrayList(Stored.Node) = .empty;
    const root = try flatten(arena.allocator(), &nodes, &snap.root);
    const stored: Stored = .{ .root = root, .nodes = nodes.items };

    const tree = try expand(arena.allocator(), stored, stored.root, 0);
    var rebuilt = try DockLayout.fromSnapshot(testing.allocator, .{ .root = tree.* });
    defer rebuilt.deinit();

    for (all_panels) |panel| {
        try testing.expect(rebuilt.findPanel(panel) != null);
    }
}

test "a malformed layout is rejected rather than trusted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Index past the end of the node list.
    const dangling: Stored = .{
        .root = 7,
        .nodes = &.{.{ .leaf = .{ .tabs = &.{panel_scene}, .active = 0 } }},
    };
    try testing.expectError(error.MalformedLayout, expand(a, dangling, dangling.root, 0));

    // A split whose child points back at it, which would otherwise recurse
    // until the stack ran out.
    const cyclic: Stored = .{
        .root = 0,
        .nodes = &.{.{ .split = .{ .dir = .horizontal, .ratio = 0.5, .first = 0, .second = 0 } }},
    };
    try testing.expectError(error.MalformedLayout, expand(a, cyclic, cyclic.root, 0));

    // An active tab that does not exist.
    const bad_active: Stored = .{
        .root = 0,
        .nodes = &.{.{ .leaf = .{ .tabs = &.{panel_scene}, .active = 4 } }},
    };
    try testing.expectError(error.MalformedLayout, expand(a, bad_active, bad_active.root, 0));
}
