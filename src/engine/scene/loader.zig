//! Turning a parsed `Document` into entities, and entities back into a
//! `Document`.
//!
//! Loading is two passes over one document. The first builds the tree and sets
//! plain properties; because sections are written parent-before-child, that
//! pass never has to look ahead. The second resolves `path("...")` properties
//! into entity handles — which cannot be folded into the first, since a path
//! may point at a node that appears later in the file.
//!
//! Paths are keyed relative to the scene root, matching the `parent="..."`
//! attribute exactly: the root is `"."`, its child is `"Player"`, and that
//! child's child is `"Player/Weapon"`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("../ecs.zig");
const hierarchy = @import("hierarchy.zig");
const path_mod = @import("path.zig");
const format = @import("format.zig");
const registry_mod = @import("registry.zig");
const value_mod = @import("value.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Hierarchy = hierarchy.Hierarchy;
const Name = path_mod.Name;
const Node = hierarchy.Node;
const PathMap = path_mod.PathMap;
const Registry = registry_mod.Registry;
const ComponentInfo = registry_mod.ComponentInfo;
const Value = value_mod.Value;

pub const Diagnostic = format.Diagnostic;
pub const Error = error{InvalidScene} || Allocator.Error;

/// A loaded scene: the entities exist in the world, and this owns the strings
/// they borrow plus the path index into them.
pub const Scene = struct {
    arena: std.heap.ArenaAllocator,
    root: Entity,
    paths: PathMap,

    pub fn deinit(self: *Scene, gpa: Allocator) void {
        self.paths.deinit(gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Looks up a node by its root-relative path: `"."`, `"Player"`,
    /// `"Player/Weapon"`.
    pub fn find(self: *const Scene, path: []const u8) ?Entity {
        return self.paths.get(path);
    }
};

const Pending = struct {
    owner: Entity,
    component: *const ComponentInfo,
    field_index: usize,
    target: []const u8,
    line: u32,
};

/// Where a document is attached, and what the caller wants to learn about it.
pub const LoadOptions = struct {
    /// Attach the document's root under this node rather than standing it up
    /// free. Restoring a deleted subtree uses this.
    parent: Entity = .none,
    /// Sibling to insert before when `parent` is set; `.none` appends.
    before: Entity = .none,
    /// Filled with every entity created, in document order. That order is the
    /// same one `saveDocument` writes in, which is what lets a caller pair
    /// saved nodes with restored ones.
    created: ?*std.ArrayList(Entity) = null,
    /// Allocator backing `created`.
    created_gpa: ?Allocator = null,
};

pub fn load(
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    doc: *const format.Document,
    diag: *Diagnostic,
) Error!Scene {
    return loadWithOptions(gpa, world, tree, reg, doc, .{}, diag);
}

pub fn loadWithOptions(
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    doc: *const format.Document,
    options: LoadOptions,
    diag: *Diagnostic,
) Error!Scene {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var paths: PathMap = .empty;
    errdefer paths.deinit(gpa);

    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(gpa);

    var root: Entity = .none;

    for (doc.nodes) |section| {
        // --- locate the parent -------------------------------------------
        var parent: Entity = .none;
        if (section.parent) |parent_path| {
            parent = paths.get(parent_path) orelse {
                diag.set(section.line, 1, "no node at parent path '{s}'; parents must appear before their children", .{parent_path});
                return error.InvalidScene;
            };
        } else if (root != .none) {
            diag.set(section.line, 1, "'{s}' has no parent, but this scene already has a root", .{section.name});
            return error.InvalidScene;
        }

        // --- node path, which doubles as the sibling-uniqueness check ----
        const node_path = if (section.parent) |parent_path|
            if (std.mem.eql(u8, parent_path, "."))
                try a.dupe(u8, section.name)
            else
                try std.fmt.allocPrint(a, "{s}/{s}", .{ parent_path, section.name })
        else
            try a.dupe(u8, ".");

        if (paths.get(node_path) != null) {
            diag.set(section.line, 1, "duplicate node path '{s}'; sibling names must be unique", .{node_path});
            return error.InvalidScene;
        }

        // --- create ------------------------------------------------------
        const e = try world.create();
        try tree.addRoot(world, e);

        // The document's own root attaches under options.parent when one was
        // given, which is how a detached subtree goes back where it came from.
        const attach_to = if (parent != .none) parent else options.parent;
        const attach_before = if (parent != .none) Entity.none else options.before;
        if (attach_to != .none) {
            tree.setParentBefore(world, e, attach_to, attach_before) catch |err| {
                diag.set(section.line, 1, "cannot attach '{s}': {s}", .{ section.name, @errorName(err) });
                return error.InvalidScene;
            };
        }
        if (options.created) |list| {
            try list.append(options.created_gpa.?, e);
        }

        _ = try world.add(e, Name{
            .text = try a.dupe(u8, section.name),
            .type_name = try a.dupe(u8, section.type_name),
        });
        try paths.put(gpa, node_path, e);
        if (root == .none) root = e;

        // --- bundle ------------------------------------------------------
        const node_type = reg.nodeType(section.type_name) orelse {
            diag.set(section.line, 1, "unknown node type '{s}'", .{section.type_name});
            return error.InvalidScene;
        };
        for (node_type.components) |component_name| {
            const info = reg.component(component_name).?; // validated at comptime
            try info.addDefault(world, e);
        }

        // --- properties --------------------------------------------------
        for (section.properties) |prop| {
            const info = reg.component(prop.component) orelse {
                diag.set(prop.line, 1, "unknown component '{s}'", .{prop.component});
                return error.InvalidScene;
            };
            const field_index = info.fieldIndex(prop.field) orelse {
                diag.set(prop.line, 1, "component '{s}' has no field '{s}'", .{ prop.component, prop.field });
                return error.InvalidScene;
            };

            // A property may name a component outside the node type's bundle;
            // bundles are a creation-time template, not a restriction.
            try info.addDefault(world, e);

            if (info.fields[field_index].kind.isReference()) {
                const target = switch (prop.value) {
                    .path => |p| p,
                    else => {
                        diag.set(prop.line, 1, "'{s}/{s}' is a node reference and needs path(\"...\")", .{ prop.component, prop.field });
                        return error.InvalidScene;
                    },
                };
                try pending.append(gpa, .{
                    .owner = e,
                    .component = info,
                    .field_index = field_index,
                    .target = try a.dupe(u8, target),
                    .line = prop.line,
                });
                continue;
            }

            // Strings outlive the document, so they move into the scene arena.
            const v: Value = switch (prop.value) {
                .string => |s| .{ .string = try a.dupe(u8, s) },
                else => prop.value,
            };

            info.setField(world, e, field_index, v) catch |err| {
                diag.set(prop.line, 1, "cannot set '{s}/{s}': {s}", .{ prop.component, prop.field, @errorName(err) });
                return error.InvalidScene;
            };
        }
    }

    // --- reference pass --------------------------------------------------
    // Deferred until now because a path may point forward, at a node that had
    // not been created when the property was read.
    for (pending.items) |ref| {
        const target = path_mod.resolve(world, ref.owner, ref.target) catch {
            diag.set(ref.line, 1, "node path '{s}' does not resolve", .{ref.target});
            return error.InvalidScene;
        };
        ref.component.setEntityField(world, ref.owner, ref.field_index, target) catch |err| {
            diag.set(ref.line, 1, "cannot set node reference: {s}", .{@errorName(err)});
            return error.InvalidScene;
        };
    }

    return .{ .arena = arena, .root = root, .paths = paths };
}

/// Parses `source` and loads it in one step.
pub fn loadSource(
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    source: []const u8,
    diag: *Diagnostic,
) Error!Scene {
    return loadSourceWithOptions(gpa, world, tree, reg, source, .{}, diag);
}

pub fn loadSourceWithOptions(
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    source: []const u8,
    options: LoadOptions,
    diag: *Diagnostic,
) Error!Scene {
    var doc = try format.parse(gpa, source, diag);
    defer doc.deinit();
    return loadWithOptions(gpa, world, tree, reg, &doc, options, diag);
}

pub const SaveError = error{UnsaveableScene} || Allocator.Error;

/// Rebuilds a document from the live entities under `root`.
///
/// Only fields that differ from a fresh component are written, so a scene
/// records what was authored rather than every default in the engine.
pub fn saveDocument(
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    root: Entity,
) SaveError!format.Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();

    var nodes: std.ArrayList(format.NodeSection) = .empty;
    try appendSection(arena.allocator(), &nodes, world, reg, root, null);

    return .{ .arena = arena, .nodes = nodes.items };
}

pub fn save(
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    root: Entity,
    w: *std.Io.Writer,
) (SaveError || std.Io.Writer.Error)!void {
    var doc = try saveDocument(gpa, world, reg, root);
    defer doc.deinit();
    try format.write(&doc, w);
}

/// Depth-first in sibling order, which is what puts parents before children.
fn appendSection(
    a: Allocator,
    nodes: *std.ArrayList(format.NodeSection),
    world: *const World,
    reg: Registry,
    e: Entity,
    parent_path: ?[]const u8,
) SaveError!void {
    const name = world.get(Name, e) orelse return error.UnsaveableScene;

    var properties: std.ArrayList(format.Property) = .empty;
    for (reg.components) |*info| {
        if (!info.has(world, e)) continue;
        for (info.fields, 0..) |field, i| {
            if (info.isDefault(world, e, i) catch continue) continue;

            const v: Value = if (field.kind.isReference()) blk: {
                const target = info.getEntityField(world, e, i) catch continue;
                if (target == .none) continue;
                break :blk .{ .path = try absolutePath(a, world, target) };
            } else info.getField(world, e, i) catch continue;

            try properties.append(a, .{
                .component = info.name,
                .field = field.name,
                .value = v,
                .line = 0,
            });
        }
    }

    try nodes.append(a, .{
        .type_name = name.type_name,
        .name = name.text,
        .parent = parent_path,
        .line = 0,
        .properties = properties.items,
    });

    // This node's own root-relative path, for its children to point at.
    const own_path = if (parent_path) |p|
        if (std.mem.eql(u8, p, "."))
            try a.dupe(u8, name.text)
        else
            try std.fmt.allocPrint(a, "{s}/{s}", .{ p, name.text })
    else
        try a.dupe(u8, ".");

    var child = (world.get(Node, e) orelse return error.UnsaveableScene).first_child;
    while (child != .none) {
        try appendSection(a, nodes, world, reg, child, own_path);
        child = (world.get(Node, child) orelse return error.UnsaveableScene).next_sibling;
    }
}

/// A `/`-anchored path, so a saved reference resolves from anywhere in the
/// tree rather than depending on where the referring node happens to sit.
fn absolutePath(a: Allocator, world: *const World, e: Entity) SaveError![]const u8 {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte('/') catch return error.UnsaveableScene;
    path_mod.writePath(world, e, &w) catch return error.UnsaveableScene;
    return a.dupe(u8, w.buffered());
}

pub const FileError = Error || std.Io.Dir.ReadFileAllocError;

/// Largest scene file we will read. Generous for text, and a bound so a
/// corrupt path cannot ask for an unbounded allocation.
pub const max_scene_bytes = 64 * 1024 * 1024;

pub fn loadFile(
    gpa: Allocator,
    io: std.Io,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    dir: std.Io.Dir,
    sub_path: []const u8,
    diag: *Diagnostic,
) FileError!Scene {
    const source = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_scene_bytes));
    defer gpa.free(source);
    return loadSource(gpa, world, tree, reg, source, diag);
}

pub fn saveFile(
    gpa: Allocator,
    io: std.Io,
    world: *const World,
    reg: Registry,
    root: Entity,
    dir: std.Io.Dir,
    sub_path: []const u8,
) !void {
    var doc = try saveDocument(gpa, world, reg, root);
    defer doc.deinit();

    var file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);

    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try format.write(&doc, &file_writer.interface);
    try file_writer.interface.flush();
}

const testing = std.testing;
const math = @import("../math.zig");
const assets = @import("../assets.zig");
const transform = @import("transform.zig");

const Transform2D = transform.Transform2D;
const Transform3D = transform.Transform3D;

const Sprite = struct {
    texture: assets.AssetId = .none,
    visible: bool = true,
    frame: u16 = 0,
};

const Label = struct {
    text: []const u8 = "",
};

const Follow = struct {
    target: Entity = .none,
    strength: f32 = 1,
};

const test_registry: Registry = .init(
    .{ Transform2D, Transform3D, Sprite, Label, Follow },
    &.{
        .{ .name = "Node", .components = &.{} },
        .{ .name = "Node2D", .components = &.{"transform2d"} },
        .{ .name = "Node3D", .components = &.{"transform3d"} },
        .{ .name = "Sprite2D", .components = &.{ "transform2d", "sprite" } },
    },
);

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn load(self: *Fixture, source: []const u8) !Scene {
        var diag: Diagnostic = .{};
        return loadSource(self.gpa, &self.world, &self.tree, test_registry, source, &diag) catch |err| {
            std.debug.print("unexpected load failure: {d}:{d}: {s}\n", .{
                diag.line, diag.column, diag.message(),
            });
            return err;
        };
    }

    fn expectLoadFailure(self: *Fixture, source: []const u8, line: u32, needle: []const u8) !void {
        var diag: Diagnostic = .{};
        const result = loadSource(self.gpa, &self.world, &self.tree, test_registry, source, &diag);
        if (result) |*scene| {
            var s = scene.*;
            s.deinit(self.gpa);
            std.debug.print("expected a load failure for:\n{s}\n", .{source});
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(Error.InvalidScene, err);
            try testing.expectEqual(line, diag.line);
            if (std.mem.indexOf(u8, diag.message(), needle) == null) {
                std.debug.print("message \"{s}\" does not mention \"{s}\"\n", .{ diag.message(), needle });
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "a scene loads into a tree" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Node2D" name="Root"]
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\transform2d/position = (0, 32)
        \\sprite/texture = asset("a3f9e2c1")
        \\
        \\[node type="Node2D" name="Weapon" parent="Player"]
        \\transform2d/position = (4, 0)
    );
    defer scene.deinit(testing.allocator);

    const root = scene.find(".").?;
    const player = scene.find("Player").?;
    const weapon = scene.find("Player/Weapon").?;

    try testing.expectEqual(root, scene.root);
    try testing.expectEqual(root, f.world.get(Node, player).?.parent);
    try testing.expectEqual(player, f.world.get(Node, weapon).?.parent);
    try testing.expectEqual(@as(u8, 2), f.world.get(Node, weapon).?.depth);

    try testing.expectEqual(@as(f32, 32), f.world.get(Transform2D, player).?.position.y);
    try testing.expectEqual(
        try assets.AssetId.parse("a3f9e2c1"),
        f.world.get(Sprite, player).?.texture,
    );
    try Hierarchy.checkInvariants(&f.world);
}

test "the node type bundle is applied, and the type name is kept" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Sprite2D" name="Root"]
    );
    defer scene.deinit(testing.allocator);

    const root = scene.root;
    try testing.expect(f.world.has(Transform2D, root));
    try testing.expect(f.world.has(Sprite, root));
    try testing.expectEqualStrings("Sprite2D", f.world.get(Name, root).?.type_name);
    try testing.expectEqualStrings("Root", f.world.get(Name, root).?.text);
}

test "a property may name a component outside the bundle" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Node2D's bundle is just transform2d, but a label is still settable —
    // bundles are a creation-time template, not a restriction.
    var scene = try f.load(
        \\[node type="Node2D" name="Root"]
        \\label/text = "extra"
    );
    defer scene.deinit(testing.allocator);

    try testing.expect(f.world.has(Label, scene.root));
    try testing.expectEqualStrings("extra", f.world.get(Label, scene.root).?.text);
}

test "loaded strings outlive the document" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = blk: {
        // The source itself goes away too, so nothing can be borrowed from it.
        const source = try testing.allocator.dupe(u8,
            \\[node type="Node" name="Root"]
            \\label/text = "kept alive"
        );
        defer testing.allocator.free(source);
        break :blk try f.load(source);
    };
    defer scene.deinit(testing.allocator);

    try testing.expectEqualStrings("kept alive", f.world.get(Label, scene.root).?.text);
    try testing.expectEqualStrings("Root", f.world.get(Name, scene.root).?.text);
}

test "node references resolve, including forward ones" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="Camera" parent="."]
        \\follow/target = path("../Player")
        \\
        \\[node type="Node" name="Player" parent="."]
    );
    defer scene.deinit(testing.allocator);

    const camera = scene.find("Camera").?;
    const player = scene.find("Player").?;
    // Camera's section precedes Player's, so this only works because
    // references are resolved in a second pass.
    try testing.expectEqual(player, f.world.get(Follow, camera).?.target);
}

test "absolute and relative references both resolve" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="A" parent="."]
        \\
        \\[node type="Node" name="Deep" parent="A"]
        \\follow/target = path("/Root/A")
        \\
        \\[node type="Node" name="Other" parent="A"]
        \\follow/target = path("../../A/Deep")
    );
    defer scene.deinit(testing.allocator);

    try testing.expectEqual(scene.find("A").?, f.world.get(Follow, scene.find("A/Deep").?).?.target);
    try testing.expectEqual(scene.find("A/Deep").?, f.world.get(Follow, scene.find("A/Other").?).?.target);
}

test "load errors point at the offending line" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    try f.expectLoadFailure(
        \\[node type="Nope" name="Root"]
    , 1, "unknown node type");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\nosuch/field = 1
    , 2, "unknown component");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\sprite/nosuch = 1
    , 2, "has no field");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\sprite/frame = "text"
    , 2, "cannot set");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\follow/target = "Player"
    , 2, "needs path");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\follow/target = path("../Ghost")
    , 2, "does not resolve");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="Child" parent="Missing"]
    , 3, "no node at parent path");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="Second"]
    , 3, "already has a root");

    try f.expectLoadFailure(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="Twin" parent="."]
        \\
        \\[node type="Node" name="Twin" parent="."]
    , 5, "sibling names must be unique");
}

test "the same name under different parents is fine" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="A" parent="."]
        \\
        \\[node type="Node" name="B" parent="."]
        \\
        \\[node type="Node" name="Body" parent="A"]
        \\
        \\[node type="Node" name="Body" parent="B"]
    );
    defer scene.deinit(testing.allocator);

    try testing.expect(scene.find("A/Body").? != scene.find("B/Body").?);
    try testing.expectEqual(@as(usize, 5), scene.paths.count());
}

test "an empty document loads to an empty scene" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load("");
    defer scene.deinit(testing.allocator);

    try testing.expectEqual(Entity.none, scene.root);
    try testing.expectEqual(@as(usize, 0), scene.paths.count());
}

test "saving writes only what differs from the defaults" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Sprite2D" name="Root"]
        \\sprite/frame = 3
    );
    defer scene.deinit(testing.allocator);

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try save(testing.allocator, &f.world, test_registry, scene.root, &w);

    // transform2d is in the bundle and sprite/visible defaults to true, so
    // neither should appear; only the authored frame does.
    try testing.expectEqualStrings(
        \\[node type="Sprite2D" name="Root"]
        \\sprite/frame = 3
        \\
    , w.buffered());
}

test "load, save, load produces the same scene" {
    const source =
        \\[node type="Node2D" name="Root"]
        \\transform2d/position = (1.5, -2)
        \\transform2d/rotation = 0.25
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\transform2d/position = (0, 32)
        \\transform2d/scale = (2, 2)
        \\sprite/texture = asset("a3f9e2c1")
        \\sprite/visible = false
        \\label/text = "hero \"one\""
        \\
        \\[node type="Node3D" name="Rig" parent="Player"]
        \\transform3d/position = (1, 2, 3)
        \\transform3d/rotation = (0, 0.7071068, 0, 0.7071068)
        \\
        \\[node type="Node" name="Camera" parent="."]
        \\follow/target = path("/Root/Player")
        \\follow/strength = 0.5
        \\
    ;

    var first: Fixture = .init(testing.allocator);
    defer first.deinit();
    var scene_a = try first.load(source);
    defer scene_a.deinit(testing.allocator);

    var buf_a: [4096]u8 = undefined;
    var w_a: std.Io.Writer = .fixed(&buf_a);
    try save(testing.allocator, &first.world, test_registry, scene_a.root, &w_a);
    const saved = w_a.buffered();

    // The hand-written source is already canonical, so saving reproduces it.
    try testing.expectEqualStrings(source, saved);

    // Reloading the saved text and saving again is a fixed point.
    var second: Fixture = .init(testing.allocator);
    defer second.deinit();
    var scene_b = try second.load(saved);
    defer scene_b.deinit(testing.allocator);

    var buf_b: [4096]u8 = undefined;
    var w_b: std.Io.Writer = .fixed(&buf_b);
    try save(testing.allocator, &second.world, test_registry, scene_b.root, &w_b);
    try testing.expectEqualStrings(saved, w_b.buffered());

    // And the reloaded scene really is equivalent, not just textually equal.
    try testing.expectEqual(scene_a.paths.count(), scene_b.paths.count());
    try testing.expectEqual(
        scene_b.find("Player").?,
        second.world.get(Follow, scene_b.find("Camera").?).?.target,
    );
    try testing.expectEqual(
        @as(f32, 2),
        second.world.get(Transform2D, scene_b.find("Player").?).?.scale.x,
    );
    try Hierarchy.checkInvariants(&second.world);
}

test "sibling order survives a round trip" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const source =
        \\[node type="Node" name="Root"]
        \\
        \\[node type="Node" name="First" parent="."]
        \\
        \\[node type="Node" name="Second" parent="."]
        \\
        \\[node type="Node" name="Third" parent="."]
        \\
    ;

    var scene = try f.load(source);
    defer scene.deinit(testing.allocator);

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try save(testing.allocator, &f.world, test_registry, scene.root, &w);
    try testing.expectEqualStrings(source, w.buffered());
}

test "a scene round-trips through the filesystem" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    const source =
        \\[node type="Node2D" name="Root"]
        \\transform2d/position = (1.5, -2)
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\sprite/frame = 3
        \\label/text = "on disk"
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "scene.tscn", .data = source });

    var first: Fixture = .init(testing.allocator);
    defer first.deinit();

    var diag: Diagnostic = .{};
    var scene = try loadFile(
        testing.allocator,
        io,
        &first.world,
        &first.tree,
        test_registry,
        tmp.dir,
        "scene.tscn",
        &diag,
    );
    defer scene.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 3), first.world.get(Sprite, scene.find("Player").?).?.frame);
    try testing.expectEqualStrings("on disk", first.world.get(Label, scene.find("Player").?).?.text);

    try saveFile(
        testing.allocator,
        io,
        &first.world,
        test_registry,
        scene.root,
        tmp.dir,
        "out.tscn",
    );

    const written = try tmp.dir.readFileAlloc(io, "out.tscn", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(source, written);
}

test "loading a missing file reports rather than crashing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var diag: Diagnostic = .{};
    try testing.expectError(error.FileNotFound, loadFile(
        testing.allocator,
        std.testing.io,
        &f.world,
        &f.tree,
        test_registry,
        tmp.dir,
        "nope.tscn",
        &diag,
    ));
}

test "a scene loaded into a world propagates transforms" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    var scene = try f.load(
        \\[node type="Node2D" name="Root"]
        \\transform2d/position = (10, 0)
        \\
        \\[node type="Node2D" name="Child" parent="."]
        \\transform2d/position = (5, 0)
    );
    defer scene.deinit(testing.allocator);

    try transform.propagateAll(&f.tree, &f.world, testing.allocator);

    const child = scene.find("Child").?;
    try testing.expectEqual(@as(f32, 15), f.world.get(Transform2D, child).?.world.origin.x);
}
