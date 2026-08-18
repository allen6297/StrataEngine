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
const instance_mod = @import("instance.zig");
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
const InstanceOf = instance_mod.InstanceOf;

pub const Diagnostic = format.Diagnostic;
pub const Error = error{InvalidScene} || Allocator.Error;

/// A loaded scene: the entities exist in the world, and this owns the strings
/// they borrow plus the path index into them.
pub const Scene = struct {
    arena: std.heap.ArenaAllocator,
    root: Entity,
    paths: PathMap,
    /// Arenas belonging to instanced sub-scenes. Their entities are part of
    /// this scene's tree, and their strings are still borrowed by `Name`
    /// components, so they live exactly as long as this scene does.
    nested: std.ArrayList(std.heap.ArenaAllocator) = .empty,

    pub fn deinit(self: *Scene, gpa: Allocator) void {
        for (self.nested.items) |*a| a.deinit();
        self.nested.deinit(gpa);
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
    /// Where `instance="..."` is resolved. Defaults to refusing, so a caller
    /// that has not wired up scene lookup gets a clear error rather than a
    /// scene that silently loads with holes in it.
    sources: instance_mod.Sources = .none,
    /// Scene files currently being loaded, outermost first. A path already on
    /// the stack is a cycle.
    stack: []const []const u8 = &.{},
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

    var nested: std.ArrayList(std.heap.ArenaAllocator) = .empty;
    errdefer {
        for (nested.items) |*n| n.deinit();
        nested.deinit(gpa);
    }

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

        // An override section deliberately names a path that already exists;
        // anything else doing so is two siblings with one name.
        const is_override = section.instance == null and section.type_name.len == 0;
        if (!is_override and paths.get(node_path) != null) {
            diag.set(section.line, 1, "duplicate node path '{s}'; sibling names must be unique", .{node_path});
            return error.InvalidScene;
        }

        // --- create, instance, or find ------------------------------------
        //
        // Three kinds of section: one that creates a node outright, one that
        // instances another scene, and one that only overrides properties on
        // a node an instance already created.
        const attach_to = if (parent != .none) parent else options.parent;
        const attach_before = if (parent != .none) Entity.none else options.before;

        const e = blk: {
            if (section.instance) |source_path| {
                const instanced = try loadInstance(gpa, world, tree, reg, section, source_path, .{
                    .parent = attach_to,
                    .before = attach_before,
                    .created = options.created,
                    .created_gpa = options.created_gpa,
                    .sources = options.sources,
                    .stack = options.stack,
                }, &nested, diag);

                // The instanced scene's own node paths become paths inside
                // this one, so an override section further down the file can
                // name a node the instance created.
                var it = instanced.paths.iterator();
                while (it.next()) |entry| {
                    const sub_path = entry.key_ptr.*;
                    const merged = if (std.mem.eql(u8, sub_path, "."))
                        node_path
                    else
                        try std.fmt.allocPrint(a, "{s}/{s}", .{ node_path, sub_path });
                    if (!std.mem.eql(u8, merged, node_path)) {
                        try paths.put(gpa, merged, entry.value_ptr.*);
                    }
                }
                var owned = instanced;
                owned.paths.deinit(gpa);

                // Renamed to what this scene calls it. The type stays whatever
                // the instanced scene's root was.
                const name = world.get(Name, owned.root).?;
                name.text = try a.dupe(u8, section.name);
                name.type_name = try a.dupe(u8, name.type_name);

                _ = try world.add(owned.root, InstanceOf{ .source = try a.dupe(u8, source_path) });
                break :blk owned.root;
            }

            if (section.type_name.len == 0) {
                break :blk paths.get(node_path) orelse {
                    diag.set(section.line, 1, "no node at '{s}' to override; a section with no 'type' must name a node an instance created", .{node_path});
                    return error.InvalidScene;
                };
            }

            const created = try world.create();
            try tree.addRoot(world, created);

            // The document's own root attaches under options.parent when one
            // was given, which is how a detached subtree goes back where it
            // came from.
            if (attach_to != .none) {
                tree.setParentBefore(world, created, attach_to, attach_before) catch |err| {
                    diag.set(section.line, 1, "cannot attach '{s}': {s}", .{ section.name, @errorName(err) });
                    return error.InvalidScene;
                };
            }
            if (options.created) |list| {
                try list.append(options.created_gpa.?, created);
            }

            _ = try world.add(created, Name{
                .text = try a.dupe(u8, section.name),
                .type_name = try a.dupe(u8, section.type_name),
            });

            // --- bundle --------------------------------------------------
            const node_type = reg.nodeType(section.type_name) orelse {
                diag.set(section.line, 1, "unknown node type '{s}'", .{section.type_name});
                return error.InvalidScene;
            };
            for (node_type.components) |component_name| {
                const info = reg.component(component_name).?; // validated at comptime
                try info.addDefault(world, created);
            }
            break :blk created;
        };

        // An override names a node that is already in the map; anything else
        // is new and claims its path here.
        if (paths.get(node_path) == null) try paths.put(gpa, node_path, e);
        if (root == .none) root = e;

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

    return .{ .arena = arena, .root = root, .paths = paths, .nested = nested };
}

/// Loads the scene a section instances, and takes ownership of its arena.
///
/// Recursive, with the stack of scene files currently open passed down so a
/// cycle is caught by name rather than by running out of memory.
fn loadInstance(
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    section: format.NodeSection,
    source_path: []const u8,
    options: LoadOptions,
    nested: *std.ArrayList(std.heap.ArenaAllocator),
    diag: *Diagnostic,
) Error!Scene {
    for (options.stack) |open| {
        if (std.mem.eql(u8, open, source_path)) {
            diag.set(section.line, 1, "'{s}' instances itself, directly or through another scene", .{source_path});
            return error.InvalidScene;
        }
    }
    if (options.stack.len >= instance_mod.max_depth) {
        diag.set(section.line, 1, "instancing nested more than {d} deep at '{s}'", .{ instance_mod.max_depth, source_path });
        return error.InvalidScene;
    }

    // Scratch, not the scene arena: the source text is only needed until it
    // has been parsed, and a provider may have had to allocate to produce it.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    const text = (try options.sources.read(options.sources.ctx, scratch.allocator(), source_path)) orelse {
        diag.set(section.line, 1, "cannot find scene '{s}' to instance", .{source_path});
        return error.InvalidScene;
    };

    var sub_diag: Diagnostic = .{};
    var sub_doc = format.parse(gpa, text, &sub_diag) catch {
        // Reported against the instanced file's own line, with this file's
        // line as the way in — otherwise the message points at a line number
        // in a file the reader is not looking at.
        diag.set(section.line, 1, "'{s}' line {d}: {s}", .{ source_path, sub_diag.line, sub_diag.message() });
        return error.InvalidScene;
    };
    defer sub_doc.deinit();

    var stack = try std.ArrayList([]const u8).initCapacity(gpa, options.stack.len + 1);
    defer stack.deinit(gpa);
    stack.appendSliceAssumeCapacity(options.stack);
    stack.appendAssumeCapacity(source_path);

    var sub_options = options;
    sub_options.stack = stack.items;

    var loaded = loadWithOptions(gpa, world, tree, reg, &sub_doc, sub_options, &sub_diag) catch |err| {
        if (err == error.InvalidScene) {
            diag.set(section.line, 1, "'{s}' line {d}: {s}", .{ source_path, sub_diag.line, sub_diag.message() });
        }
        return err;
    };

    // Everything the sub-scene allocated is still referenced by its entities,
    // so its arena and any it nested come along.
    errdefer loaded.deinit(gpa);
    try nested.append(gpa, loaded.arena);
    for (loaded.nested.items) |a| try nested.append(gpa, a);
    loaded.nested.deinit(gpa);

    return loaded;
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
pub const SaveOptions = struct {
    /// Where an instanced scene is re-read so the saver can write only what
    /// differs from it. Without one, an instance is written as a header with
    /// every non-default property under it — correct, just not small.
    sources: instance_mod.Sources = .none,
    /// Backs the scratch world used for that comparison.
    gpa: ?Allocator = null,
};

pub fn saveDocument(
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    root: Entity,
) SaveError!format.Document {
    return saveDocumentWithOptions(gpa, world, reg, root, .{});
}

pub fn saveDocumentWithOptions(
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    root: Entity,
    options: SaveOptions,
) SaveError!format.Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();

    var nodes: std.ArrayList(format.NodeSection) = .empty;
    var ctx: SaveContext = .{
        .a = arena.allocator(),
        .gpa = options.gpa orelse gpa,
        .world = world,
        .reg = reg,
        .sources = options.sources,
    };
    try appendSection(&ctx, &nodes, root, null, null);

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

pub fn saveWithOptions(
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    root: Entity,
    options: SaveOptions,
    w: *std.Io.Writer,
) (SaveError || std.Io.Writer.Error)!void {
    var doc = try saveDocumentWithOptions(gpa, world, reg, root, options);
    defer doc.deinit();
    try format.write(&doc, w);
}

const SaveContext = struct {
    a: Allocator,
    gpa: Allocator,
    world: *const World,
    reg: Registry,
    sources: instance_mod.Sources,
};

/// A loaded copy of an instanced scene, kept only long enough to compare
/// against. Its entities live in a throwaway world, so nothing here can
/// disturb the world being saved.
const Baseline = struct {
    world: World,
    tree: Hierarchy,
    scene: Scene,
    gpa: Allocator,

    fn open(ctx: *const SaveContext, source_path: []const u8) ?Baseline {
        var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer scratch.deinit();

        const text = (ctx.sources.read(ctx.sources.ctx, scratch.allocator(), source_path) catch return null) orelse return null;

        var diag: Diagnostic = .{};
        var doc = format.parse(ctx.gpa, text, &diag) catch return null;
        defer doc.deinit();

        var self: Baseline = .{
            .world = .init(ctx.gpa),
            .tree = .empty,
            .scene = undefined,
            .gpa = ctx.gpa,
        };
        errdefer {
            self.tree.deinit(ctx.gpa);
            self.world.deinit();
        }

        self.scene = loadWithOptions(
            ctx.gpa,
            &self.world,
            &self.tree,
            ctx.reg,
            &doc,
            .{ .sources = ctx.sources },
            &diag,
        ) catch {
            self.tree.deinit(ctx.gpa);
            self.world.deinit();
            return null;
        };
        return self;
    }

    fn deinit(self: *Baseline) void {
        self.scene.deinit(self.gpa);
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    /// The value the instanced scene gives this field at `path`, or null when
    /// the scene has no such node or no such component on it.
    fn valueAt(
        self: *const Baseline,
        path: []const u8,
        info: *const ComponentInfo,
        field_index: usize,
    ) ?Value {
        const e = self.scene.find(path) orelse return null;
        if (!info.has(&self.world, e)) return null;
        return info.getField(&self.world, e, field_index) catch null;
    }

    fn has(self: *const Baseline, path: []const u8) bool {
        return self.scene.find(path) != null;
    }
};

/// Depth-first in sibling order, which is what puts parents before children.
///
/// `baseline` is the instanced scene the current subtree came from, and
/// `inner_path` is where this node sits inside it. Both are null outside an
/// instance, which is the ordinary case and writes every non-default field.
fn appendSection(
    ctx: *SaveContext,
    nodes: *std.ArrayList(format.NodeSection),
    e: Entity,
    parent_path: ?[]const u8,
    inherited: ?Inherited,
) SaveError!void {
    const name = ctx.world.get(Name, e) orelse return error.UnsaveableScene;

    // A node that instances another scene starts a new baseline; one inside an
    // instance keeps the enclosing scene's.
    var opened: ?Baseline = null;
    defer if (opened) |*b| b.deinit();

    var scope = inherited;
    var instance_source: ?[]const u8 = null;

    if (ctx.world.get(InstanceOf, e)) |marker| {
        instance_source = marker.source;
        opened = Baseline.open(ctx, marker.source);
        scope = if (opened) |*b| .{ .baseline = b, .path = "." } else null;
    }

    // Whether the instanced scene already has this node. If it does, its type
    // is that scene's business and this file only records the differences.
    const from_instance = instance_source == null and
        if (scope) |sc| sc.baseline.has(sc.path) else false;

    var properties: std.ArrayList(format.Property) = .empty;
    for (ctx.reg.components) |*info| {
        if (!info.has(ctx.world, e)) continue;
        for (info.fields, 0..) |field, i| {
            const v: Value = if (field.kind.isReference()) blk: {
                const target = info.getEntityField(ctx.world, e, i) catch continue;
                if (target == .none) continue;
                break :blk .{ .path = try absolutePath(ctx.a, ctx.world, target) };
            } else info.getField(ctx.world, e, i) catch continue;

            // Inside an instance the baseline replaces the default as what
            // "unchanged" means: a field the instanced scene set to something
            // non-default is not an override just for being non-default.
            if (scope) |sc| {
                if (sc.baseline.valueAt(sc.path, info, i)) |was| {
                    if (Value.eql(was, v)) continue;
                    try properties.append(ctx.a, .{
                        .component = info.name,
                        .field = field.name,
                        .value = v,
                        .line = 0,
                    });
                    continue;
                }
            }

            if (info.isDefault(ctx.world, e, i) catch continue) continue;
            try properties.append(ctx.a, .{
                .component = info.name,
                .field = field.name,
                .value = v,
                .line = 0,
            });
        }
    }

    // This node's own root-relative path, for its children to point at.
    const own_path = if (parent_path) |p|
        if (std.mem.eql(u8, p, "."))
            try ctx.a.dupe(u8, name.text)
        else
            try std.fmt.allocPrint(ctx.a, "{s}/{s}", .{ p, name.text })
    else
        try ctx.a.dupe(u8, ".");

    // An unchanged node inside an instance needs no section at all; its
    // children are still walked, because one of them may have changed.
    const emit = !from_instance or properties.items.len != 0;
    if (emit) {
        try nodes.append(ctx.a, .{
            // No type when the instanced scene already says what this is.
            .type_name = if (from_instance or instance_source != null) "" else name.type_name,
            .name = name.text,
            .parent = parent_path,
            .instance = instance_source,
            .line = 0,
            .properties = properties.items,
        });
    }

    var child = (ctx.world.get(Node, e) orelse return error.UnsaveableScene).first_child;
    while (child != .none) {
        const child_name = ctx.world.get(Name, child) orelse return error.UnsaveableScene;
        const child_scope: ?Inherited = if (scope) |sc| .{
            .baseline = sc.baseline,
            .path = if (std.mem.eql(u8, sc.path, "."))
                try ctx.a.dupe(u8, child_name.text)
            else
                try std.fmt.allocPrint(ctx.a, "{s}/{s}", .{ sc.path, child_name.text }),
        } else null;

        try appendSection(ctx, nodes, child, own_path, child_scope);
        child = (ctx.world.get(Node, child) orelse return error.UnsaveableScene).next_sibling;
    }
}

/// Which instanced scene the node being saved came from, and where in it.
const Inherited = struct {
    baseline: *const Baseline,
    path: []const u8,
};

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
    // Instances resolve against the same directory the scene came from, which
    // is what makes a path in a scene file mean the same thing wherever the
    // process happens to have been started.
    const dir_sources: instance_mod.DirSources = .{ .io = io, .dir = dir };
    return loadFileWithOptions(gpa, io, world, tree, reg, dir, sub_path, .{
        .sources = dir_sources.sources(),
    }, diag);
}

pub fn loadFileWithOptions(
    gpa: Allocator,
    io: std.Io,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    dir: std.Io.Dir,
    sub_path: []const u8,
    options: LoadOptions,
    diag: *Diagnostic,
) FileError!Scene {
    const source = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_scene_bytes));
    defer gpa.free(source);
    return loadSourceWithOptions(gpa, world, tree, reg, source, options, diag);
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
    return saveFileWithOptions(gpa, io, world, reg, root, dir, sub_path, .{});
}

pub fn saveFileWithOptions(
    gpa: Allocator,
    io: std.Io,
    world: *const World,
    reg: Registry,
    root: Entity,
    dir: std.Io.Dir,
    sub_path: []const u8,
    options: SaveOptions,
) !void {
    var doc = try saveDocumentWithOptions(gpa, world, reg, root, options);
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

/// Scene files by name, for tests that instance without touching a disk.
const Library = struct {
    entries: []const struct { []const u8, []const u8 },

    fn sources(self: *const Library) instance_mod.Sources {
        return .{ .ctx = @constCast(self), .read = read };
    }

    fn read(ctx: ?*anyopaque, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
        _ = a;
        const self: *const Library = @ptrCast(@alignCast(ctx.?));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry[0], path)) return entry[1];
        }
        return null;
    }
};

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    /// Loads `source`, resolving any `instance=` against `library`.
    fn loadWith(self: *Fixture, library: *const Library, source: []const u8) !Scene {
        var diag: Diagnostic = .{};
        var doc = format.parse(self.gpa, source, &diag) catch |err| {
            std.debug.print("parse failed at {d}:{d}: {s}\n", .{ diag.line, diag.column, diag.message() });
            return err;
        };
        defer doc.deinit();
        return loadWithOptions(
            self.gpa,
            &self.world,
            &self.tree,
            test_registry,
            &doc,
            .{ .sources = library.sources() },
            &diag,
        ) catch |err| {
            std.debug.print("load failed at {d}:{d}: {s}\n", .{ diag.line, diag.column, diag.message() });
            return err;
        };
    }

    /// Round-trips a scene: load with `library`, save, and return the text.
    fn resave(self: *Fixture, library: *const Library, source: []const u8) ![]u8 {
        var scene = try self.loadWith(library, source);
        defer scene.deinit(self.gpa);

        var out: std.Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        try saveWithOptions(self.gpa, &self.world, test_registry, scene.root, .{
            .sources = library.sources(),
        }, &out.writer);
        return out.toOwnedSlice();
    }

    /// Loads expecting failure, and checks the message says why.
    fn expectLoadWithError(self: *Fixture, library: *const Library, source: []const u8, needle: []const u8) !void {
        var diag: Diagnostic = .{};
        var doc = try format.parse(self.gpa, source, &diag);
        defer doc.deinit();

        const result = loadWithOptions(
            self.gpa,
            &self.world,
            &self.tree,
            test_registry,
            &doc,
            .{ .sources = library.sources() },
            &diag,
        );
        if (result) |scene| {
            var owned = scene;
            owned.deinit(self.gpa);
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqual(error.InvalidScene, err);
            if (std.mem.indexOf(u8, diag.message(), needle) == null) {
                std.debug.print("message \"{s}\" does not mention \"{s}\"\n", .{ diag.message(), needle });
                return error.TestUnexpectedResult;
            }
        }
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

test "an instanced scene becomes a subtree" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Sprite2D" name="Player"]
            \\transform2d/position = (10, 20)
            \\
            \\[node type="Node2D" name="Weapon" parent="."]
            \\transform2d/position = (4, 0)
            ,
        },
    } };

    var scene = try f.loadWith(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\transform2d/rotation = 0.5
    );
    defer scene.deinit(testing.allocator);

    const hero = scene.find("Hero").?;
    // The whole subtree came along, addressable by path inside this scene.
    const weapon = scene.find("Hero/Weapon").?;
    try testing.expectEqual(hero, f.world.get(Node, weapon).?.parent);
    try testing.expectEqual(scene.root, f.world.get(Node, hero).?.parent);

    // Renamed to what this scene calls it, but still the instanced root's type.
    const name = f.world.get(Name, hero).?;
    try testing.expectEqualStrings("Hero", name.text);
    try testing.expectEqualStrings("Sprite2D", name.type_name);

    // The override won, and the fields it did not mention kept the values the
    // instanced scene gave them.
    try testing.expectEqual(@as(f32, 0.5), f.world.get(Transform2D, hero).?.rotation);
    try testing.expectEqual(@as(f32, 10), f.world.get(Transform2D, hero).?.position.x);
    try testing.expectEqual(@as(f32, 20), f.world.get(Transform2D, hero).?.position.y);
    try testing.expectEqual(@as(f32, 4), f.world.get(Transform2D, weapon).?.position.x);

    try testing.expectEqualStrings("player.tscn", f.world.get(InstanceOf, hero).?.source);
    try Hierarchy.checkInvariants(&f.world);
}

test "a section with no type overrides a node the instance created" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Node2D" name="Player"]
            \\
            \\[node type="Sprite2D" name="Weapon" parent="."]
            \\transform2d/position = (4, 0)
            \\sprite/frame = 3
            ,
        },
    } };

    var scene = try f.loadWith(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node name="Weapon" parent="Hero"]
        \\transform2d/position = (99, 0)
    );
    defer scene.deinit(testing.allocator);

    const weapon = scene.find("Hero/Weapon").?;
    // Overridden, and no second node was created alongside it.
    try testing.expectEqual(@as(f32, 99), f.world.get(Transform2D, weapon).?.position.x);
    try testing.expectEqual(@as(u16, 3), f.world.get(Sprite, weapon).?.frame);
    // Exactly one child: the override reused the node rather than adding one.
    const hero_node = f.world.get(Node, scene.find("Hero").?).?;
    try testing.expectEqual(weapon, hero_node.first_child);
    try testing.expectEqual(Entity.none, f.world.get(Node, weapon).?.next_sibling);
    try Hierarchy.checkInvariants(&f.world);
}

test "the same scene instanced twice gives two independent subtrees" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "enemy.tscn",
            \\[node type="Node2D" name="Enemy"]
            \\transform2d/position = (1, 1)
            ,
        },
    } };

    var scene = try f.loadWith(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="A" parent="." instance="enemy.tscn"]
        \\transform2d/position = (10, 0)
        \\
        \\[node name="B" parent="." instance="enemy.tscn"]
    );
    defer scene.deinit(testing.allocator);

    const a = scene.find("A").?;
    const b = scene.find("B").?;
    try testing.expect(a != b);
    // Overriding one must not touch the other.
    try testing.expectEqual(@as(f32, 10), f.world.get(Transform2D, a).?.position.x);
    try testing.expectEqual(@as(f32, 1), f.world.get(Transform2D, b).?.position.x);
}

test "instances nest" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "wheel.tscn",
            \\[node type="Sprite2D" name="Wheel"]
            \\sprite/frame = 7
            ,
        },
        .{
            "car.tscn",
            \\[node type="Node2D" name="Car"]
            \\
            \\[node name="Front" parent="." instance="wheel.tscn"]
            ,
        },
    } };

    var scene = try f.loadWith(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Racer" parent="." instance="car.tscn"]
    );
    defer scene.deinit(testing.allocator);

    // Paths compose all the way down through both levels.
    const wheel = scene.find("Racer/Front").?;
    try testing.expectEqual(@as(u16, 7), f.world.get(Sprite, wheel).?.frame);
    // Named by the scene that instanced it, typed by the scene it came from.
    try testing.expectEqualStrings("Front", f.world.get(Name, wheel).?.text);
    try testing.expectEqualStrings("Sprite2D", f.world.get(Name, wheel).?.type_name);
    try Hierarchy.checkInvariants(&f.world);
}

test "a scene that instances itself is rejected rather than looping forever" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "a.tscn",
            \\[node type="Node2D" name="A"]
            \\
            \\[node name="Inner" parent="." instance="b.tscn"]
            ,
        },
        .{
            "b.tscn",
            \\[node type="Node2D" name="B"]
            \\
            \\[node name="Inner" parent="." instance="a.tscn"]
            ,
        },
    } };

    // Indirect, which is the case a naive "is this me?" check misses.
    try f.expectLoadWithError(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Loop" parent="." instance="a.tscn"]
    , "instances itself");
}

test "instancing a scene that does not exist is reported" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{} };
    try f.expectLoadWithError(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Ghost" parent="." instance="missing.tscn"]
    , "cannot find scene");
}

test "an error inside an instanced scene names that file" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "broken.tscn",
            \\[node type="NotAType" name="Oops"]
            ,
        },
    } };

    // Without the file name the line number points into a file the reader is
    // not looking at, which is worse than no location at all.
    try f.expectLoadWithError(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="X" parent="." instance="broken.tscn"]
    , "broken.tscn");
}

test "instancing without a source provider is refused, not ignored" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // The default provider resolves nothing. A caller that forgot to wire
    // scene lookup up should hear about it rather than get a scene with a
    // node quietly missing from it.
    var diag: Diagnostic = .{};
    const result = loadSource(f.gpa, &f.world, &f.tree, test_registry,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="X" parent="." instance="anything.tscn"]
    , &diag);
    try testing.expectError(error.InvalidScene, result);
}

test "overriding a node no instance created is an error" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{} };
    // A typo in an override path would otherwise silently do nothing.
    try f.expectLoadWithError(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Nobody" parent="."]
        \\transform2d/position = (1, 2)
    , "to override");
}

test "saving an instance writes the header and only the overrides" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Sprite2D" name="Player"]
            \\transform2d/position = (10, 20)
            \\sprite/frame = 5
            \\
            \\[node type="Node2D" name="Weapon" parent="."]
            \\transform2d/position = (4, 0)
            ,
        },
    } };

    const text = try f.resave(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\transform2d/rotation = 0.5
    );
    defer testing.allocator.free(text);

    // The whole point: the instanced scene's own values are not repeated, so
    // changing player.tscn changes every scene that instances it.
    try testing.expectEqualStrings(
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\transform2d/rotation = 0.5
        \\
    , text);
}

test "an unchanged instance saves as a bare header" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "enemy.tscn",
            \\[node type="Sprite2D" name="Enemy"]
            \\transform2d/position = (10, 20)
            \\sprite/frame = 5
            ,
        },
    } };

    const text = try f.resave(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Guard" parent="." instance="enemy.tscn"]
    );
    defer testing.allocator.free(text);

    // Non-default is not the same as overridden. Without a baseline these
    // would all be written back out and the instance would stop tracking its
    // source.
    try testing.expectEqualStrings(
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Guard" parent="." instance="enemy.tscn"]
        \\
    , text);
}

test "a changed node inside an instance saves as a typeless override" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Node2D" name="Player"]
            \\
            \\[node type="Sprite2D" name="Weapon" parent="."]
            \\transform2d/position = (4, 0)
            \\sprite/frame = 3
            ,
        },
    } };

    const text = try f.resave(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node name="Weapon" parent="Hero"]
        \\sprite/frame = 9
    );
    defer testing.allocator.free(text);

    // frame changed and position did not, so only frame is written — and the
    // node keeps no type, because player.tscn already says what it is.
    try testing.expectEqualStrings(
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node name="Weapon" parent="Hero"]
        \\sprite/frame = 9
        \\
    , text);
}

test "a node added under an instance keeps its type" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Node2D" name="Player"]
            ,
        },
    } };

    const text = try f.resave(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node type="Sprite2D" name="Hat" parent="Hero"]
        \\sprite/frame = 2
    );
    defer testing.allocator.free(text);

    // player.tscn has no Hat, so this scene has to say what one is.
    try testing.expectEqualStrings(
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node type="Sprite2D" name="Hat" parent="Hero"]
        \\sprite/frame = 2
        \\
    , text);
}

test "an instanced scene round-trips through load, save, load" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Sprite2D" name="Player"]
            \\transform2d/position = (10, 20)
            \\
            \\[node type="Node2D" name="Weapon" parent="."]
            \\transform2d/position = (4, 0)
            ,
        },
    } };

    const original =
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\transform2d/rotation = 0.5
        \\
        \\[node name="Weapon" parent="Hero"]
        \\transform2d/position = (99, 0)
        \\
    ;

    const once = try f.resave(&library, original);
    defer testing.allocator.free(once);
    try testing.expectEqualStrings(original, once);

    // And a second pass changes nothing, which is what makes saving safe to
    // do repeatedly.
    var g: Fixture = .init(testing.allocator);
    defer g.deinit();
    const twice = try g.resave(&library, once);
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings(once, twice);
}

test "without a source provider an instance still saves, just verbosely" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "enemy.tscn",
            \\[node type="Sprite2D" name="Enemy"]
            \\sprite/frame = 5
            ,
        },
    } };

    var scene = try f.loadWith(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Guard" parent="." instance="enemy.tscn"]
    );
    defer scene.deinit(testing.allocator);

    // Saving with no way to re-read the source cannot know what is an
    // override, so it writes everything non-default. Wrong-looking but not
    // lossy — reloading gives the same world — and far better than dropping
    // properties it could not classify.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try save(testing.allocator, &f.world, test_registry, scene.root, &out.writer);

    try testing.expect(std.mem.indexOf(u8, out.written(), "instance=\"enemy.tscn\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "sprite/frame = 5") != null);
}

test "a node added under an instance lands after the instanced children" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const library: Library = .{ .entries = &.{
        .{
            "player.tscn",
            \\[node type="Node2D" name="Player"]
            \\
            \\[node type="Node2D" name="Weapon" parent="."]
            ,
        },
    } };

    // Known limitation, pinned here so it is a decision rather than a
    // surprise: sibling order inside an instance is whatever the instanced
    // scene says, and locally-added nodes are appended after it. A file that
    // puts Hat first cannot express that, because reloading rebuilds the
    // instance's own children first. Godot solves this with an `index`
    // attribute on the override section; Strata does not have one yet.
    const text = try f.resave(&library,
        \\[node type="Node2D" name="World"]
        \\
        \\[node name="Hero" parent="." instance="player.tscn"]
        \\
        \\[node type="Node2D" name="Hat" parent="Hero"]
        \\
        \\[node name="Weapon" parent="Hero"]
        \\transform2d/rotation = 1
    );
    defer testing.allocator.free(text);

    // Weapon comes first on the way back out, whatever the input order was.
    const weapon_at = std.mem.indexOf(u8, text, "name=\"Weapon\"").?;
    const hat_at = std.mem.indexOf(u8, text, "name=\"Hat\"").?;
    try testing.expect(weapon_at < hat_at);
}
