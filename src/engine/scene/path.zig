//! Node names and the path lookups built on them.
//!
//! Names are unique among siblings, not globally — that is what makes a path
//! like `"Player/Weapon"` unambiguous, and it is the constraint the editor has
//! to enforce at create and rename time.
//!
//! Because a bare name is *not* unique, the scene's lookup table is keyed by
//! path from the root rather than by name. Resolution comes in two flavours:
//! structural (`"../Player"`, walked from a starting node through parent and
//! child links) and absolute (`"Player/Weapon"`, from the scene root).

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("../ecs.zig");
const hierarchy = @import("hierarchy.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Node = hierarchy.Node;

/// A node's identity: what it is called, and which node type created it.
///
/// Both strings are borrowed — the owning scene's arena holds the bytes.
///
/// This is deliberately *not* a registered component. Both fields live in the
/// section header rather than in property lines, so exposing them to the
/// registry would offer a second, conflicting way to write the same thing.
///
/// `type_name` is stored rather than re-derived from the component set,
/// because a node can carry components beyond its type's bundle — a `Script`
/// added to a `Sprite2D` — so the set no longer identifies the type.
pub const Name = struct {
    text: []const u8 = "",
    type_name: []const u8 = "Node",
};

pub const PathError = error{
    /// A segment named no existing child, or `..` ran off the top of the tree.
    NotFound,
    /// A path component was empty, e.g. `"a//b"`.
    Malformed,
};

/// Finds the child of `parent` called `name`, or null. `parent` of `.none`
/// searches roots.
pub fn childNamed(world: *const World, parent: Entity, name: []const u8) ?Entity {
    if (parent == .none) {
        const pool = world.pool(Node) orelse return null;
        for (pool.entities(), pool.values()) |e, node| {
            if (node.parent != .none) continue;
            if (nameOf(world, e)) |n| {
                if (std.mem.eql(u8, n, name)) return e;
            }
        }
        return null;
    }

    var child = (world.get(Node, parent) orelse return null).first_child;
    while (child != .none) {
        if (nameOf(world, child)) |n| {
            if (std.mem.eql(u8, n, name)) return child;
        }
        child = (world.get(Node, child) orelse return null).next_sibling;
    }
    return null;
}

pub fn nameOf(world: *const World, e: Entity) ?[]const u8 {
    const name = world.get(Name, e) orelse return null;
    return name.text;
}

/// Resolves `path` relative to `from`.
///
/// A leading `/` anchors the path at the scene root; `.` is the current node,
/// `..` its parent. Anything else is a child name. This mirrors the node paths
/// scripts use, and is what the loader's reference pass calls.
pub fn resolve(world: *const World, from: Entity, path: []const u8) PathError!Entity {
    var current = from;
    var rest = path;

    if (rest.len > 0 and rest[0] == '/') {
        current = .none; // start above the roots
        rest = rest[1..];
        if (rest.len == 0) return error.NotFound;
    }

    var it = std.mem.splitScalar(u8, rest, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) return error.Malformed;
        if (std.mem.eql(u8, segment, ".")) continue;

        if (std.mem.eql(u8, segment, "..")) {
            if (current == .none) return error.NotFound;
            current = (world.get(Node, current) orelse return error.NotFound).parent;
            continue;
        }

        current = childNamed(world, current, segment) orelse return error.NotFound;
    }

    if (current == .none) return error.NotFound;
    return current;
}

/// Writes the absolute path of `e` — the names from its root down to it,
/// separated by `/`. This is the inverse of `resolve` and is what the saver
/// uses to turn an entity handle back into `path("...")`.
pub fn writePath(world: *const World, e: Entity, w: *std.Io.Writer) (std.Io.Writer.Error || PathError)!void {
    var chain: [hierarchy.max_depth]Entity = undefined;
    var len: usize = 0;

    var current = e;
    while (current != .none) {
        if (len == chain.len) return error.NotFound;
        chain[len] = current;
        len += 1;
        current = (world.get(Node, current) orelse return error.NotFound).parent;
    }

    var i = len;
    while (i > 0) {
        i -= 1;
        if (i != len - 1) try w.writeByte('/');
        try w.writeAll(nameOf(world, chain[i]) orelse return error.NotFound);
    }
}

/// Path-to-entity index for a loaded scene.
///
/// Keys are absolute paths owned by the caller's arena; the map only borrows
/// them. This is runtime infrastructure, not an editor convenience — a script
/// calling `get_node("...")` at runtime needs it, and only the reverse
/// direction (entity to authoring node) is editor-only.
pub const PathMap = struct {
    entries: std.StringHashMapUnmanaged(Entity) = .empty,

    pub const empty: PathMap = .{};

    pub fn deinit(self: *PathMap, gpa: Allocator) void {
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    pub fn put(self: *PathMap, gpa: Allocator, path: []const u8, e: Entity) Allocator.Error!void {
        try self.entries.put(gpa, path, e);
    }

    pub fn get(self: *const PathMap, path: []const u8) ?Entity {
        return self.entries.get(path);
    }

    pub fn count(self: *const PathMap) usize {
        return self.entries.count();
    }

    /// Every path and the node it names, in no particular order. Instancing
    /// needs this to fold a sub-scene's paths into the scene that instanced
    /// it, prefixed by where it was attached.
    pub fn iterator(self: *const PathMap) std.StringHashMapUnmanaged(Entity).Iterator {
        return self.entries.iterator();
    }
};

const testing = std.testing;

const Fixture = struct {
    world: World,
    tree: hierarchy.Hierarchy,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    fn node(self: *Fixture, parent: Entity, name: []const u8) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        _ = try self.world.add(e, Name{ .text = name });
        return e;
    }
};

test "resolve walks down by child name" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const player = try f.node(root, "Player");
    const weapon = try f.node(player, "Weapon");

    try testing.expectEqual(player, try resolve(&f.world, root, "Player"));
    try testing.expectEqual(weapon, try resolve(&f.world, root, "Player/Weapon"));
    try testing.expectEqual(weapon, try resolve(&f.world, player, "Weapon"));
    try testing.expectEqual(root, try resolve(&f.world, root, "."));
}

test "resolve walks up with .." {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const player = try f.node(root, "Player");
    const weapon = try f.node(player, "Weapon");
    const enemy = try f.node(root, "Enemy");

    try testing.expectEqual(player, try resolve(&f.world, weapon, ".."));
    try testing.expectEqual(root, try resolve(&f.world, weapon, "../.."));
    try testing.expectEqual(enemy, try resolve(&f.world, weapon, "../../Enemy"));
    try testing.expectEqual(enemy, try resolve(&f.world, player, "../Enemy"));
}

test "a leading slash anchors at the root" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const player = try f.node(root, "Player");
    const weapon = try f.node(player, "Weapon");

    try testing.expectEqual(root, try resolve(&f.world, weapon, "/Root"));
    try testing.expectEqual(weapon, try resolve(&f.world, root, "/Root/Player/Weapon"));
}

test "sibling names only need to be unique among siblings" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const a = try f.node(root, "A");
    const b = try f.node(root, "B");
    // Both branches have a child called "Body" — a bare name is ambiguous,
    // which is exactly why lookups are path-keyed.
    const a_body = try f.node(a, "Body");
    const b_body = try f.node(b, "Body");

    try testing.expect(a_body != b_body);
    try testing.expectEqual(a_body, try resolve(&f.world, root, "A/Body"));
    try testing.expectEqual(b_body, try resolve(&f.world, root, "B/Body"));
}

test "bad paths are rejected" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const child = try f.node(root, "Child");

    try testing.expectError(error.NotFound, resolve(&f.world, root, "Nope"));
    try testing.expectError(error.NotFound, resolve(&f.world, root, "Child/Nope"));
    try testing.expectError(error.NotFound, resolve(&f.world, child, "../../.."));
    try testing.expectError(error.Malformed, resolve(&f.world, root, "Child//X"));
}

test "writePath is the inverse of resolve" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.node(.none, "Root");
    const player = try f.node(root, "Player");
    const weapon = try f.node(player, "Weapon");

    var buf: [128]u8 = undefined;
    for ([_]Entity{ root, player, weapon }) |e| {
        // writePath emits an absolute path, so round-tripping it needs the
        // leading slash that anchors resolution at the root.
        buf[0] = '/';
        var w: std.Io.Writer = .fixed(buf[1..]);
        try writePath(&f.world, e, &w);
        const absolute = buf[0 .. 1 + w.buffered().len];
        try testing.expectEqual(e, try resolve(&f.world, weapon, absolute));
    }

    var w: std.Io.Writer = .fixed(&buf);
    try writePath(&f.world, weapon, &w);
    try testing.expectEqualStrings("Root/Player/Weapon", w.buffered());
}

test "the path map indexes by absolute path" {
    var map: PathMap = .empty;
    defer map.deinit(testing.allocator);

    const a: Entity = .init(1, 0);
    const b: Entity = .init(2, 0);
    try map.put(testing.allocator, "Root/A/Body", a);
    try map.put(testing.allocator, "Root/B/Body", b);

    try testing.expectEqual(a, map.get("Root/A/Body").?);
    try testing.expectEqual(b, map.get("Root/B/Body").?);
    try testing.expect(map.get("Body") == null);
    try testing.expectEqual(@as(usize, 2), map.count());
}
