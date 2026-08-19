//! The edited scene, and the undo history over it.
//!
//! Every mutation here is reversible. That is the whole reason this layer
//! exists rather than the editor poking the world directly.
//!
//! **Why nodes have their own IDs.** Undoing a node's creation destroys its
//! entity, and redoing creates a fresh one with a different handle — handles
//! are generational precisely so the old one stays dead. Any history entry
//! holding a raw `Entity` would therefore be stale the moment an earlier
//! create/delete is undone and redone. So the history speaks in `NodeId`,
//! which is stable for the whole session, and the id-to-entity binding is
//! rebuilt whenever a node comes back. This is also the identity the editor's
//! tree view and selection use.
//!
//! `NodeId` is session-scoped and never serialised: scene files address nodes
//! by path, and entity handles are runtime-only.
//!
//! **Restoring a deleted subtree** goes through the scene format. Deleting
//! serialises the subtree and destroys it; undo re-loads that text under the
//! recorded parent, at the recorded sibling position, and rebinds the saved
//! IDs to the new entities. Save and load agree on pre-order traversal, which
//! is what makes pairing them up sound.

const std = @import("std");
const Allocator = std.mem.Allocator;

const strata = @import("Strata");

const Entity = strata.Entity;
const World = strata.World;
const Hierarchy = strata.Hierarchy;
const Node = strata.scene.Node;
const Name = strata.scene.path.Name;
const Registry = strata.scene.Registry;
const ComponentInfo = strata.scene.registry.ComponentInfo;
const Value = strata.scene.Value;
const format = strata.scene.format;
const loader = strata.scene.loader;

/// Stable within a session. Never written to a scene file.
pub const NodeId = enum(u32) {
    none = 0,
    _,
};

pub const Error = error{
    UnknownNode,
    UnknownComponent,
    UnknownField,
    /// The tree rejected a reparent (cycle, depth, bad sibling).
    IllegalMove,
    /// A field write the registry refused.
    BadValue,
    /// Restoring a subtree failed to round-trip. A bug, not user error.
    RestoreFailed,
} || Allocator.Error;

const Existence = struct {
    id: NodeId,
    parent: NodeId,
    before: NodeId,
    /// Whether applying this edit forward creates the node or destroys it.
    creates: bool,
    /// Serialised subtree, filled the first time the node is destroyed and
    /// reused thereafter — nothing can modify it between an undo and a redo,
    /// because any new edit truncates the redo range.
    source: []const u8 = "",
    /// IDs in pre-order, to rebind against the restored entities.
    ids: []const NodeId = &.{},
};

const Edit = union(enum) {
    rename: struct { id: NodeId, from: []const u8, to: []const u8 },
    set_field: struct {
        id: NodeId,
        component: *const ComponentInfo,
        field: u32,
        from: Value,
        to: Value,
    },
    set_reference: struct {
        id: NodeId,
        component: *const ComponentInfo,
        field: u32,
        from: NodeId,
        to: NodeId,
    },
    add_component: struct { id: NodeId, component: *const ComponentInfo },
    remove_component: struct {
        id: NodeId,
        component: *const ComponentInfo,
        snapshot: *const anyopaque,
    },
    reparent: struct {
        id: NodeId,
        from_parent: NodeId,
        from_before: NodeId,
        to_parent: NodeId,
        to_before: NodeId,
    },
    existence: Existence,
};

/// One user action. Grouping is what keeps "set position" from becoming three
/// undo steps when a drag writes x, y and rotation.
const Group = struct {
    start: u32,
    end: u32,
    label: []const u8,
};

pub const Document = struct {
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    reg: Registry,
    /// How an instanced scene is resolved when a detached subtree is reloaded
    /// by undo. Without it, undoing the deletion of an instance would fail.
    sources: strata.scene.instance.Sources = .none,

    /// Holds names, component snapshots and serialised subtrees. Lives as long
    /// as the history does, since undo may need any of it again.
    arena: std.heap.ArenaAllocator,

    to_entity: std.AutoHashMapUnmanaged(NodeId, Entity) = .empty,
    to_id: std.AutoHashMapUnmanaged(Entity, NodeId) = .empty,
    next_id: u32 = 1,

    edits: std.ArrayList(Edit) = .empty,
    groups: std.ArrayList(Group) = .empty,
    /// Number of groups currently applied. Everything at or past this is redo.
    cursor: u32 = 0,
    /// Where `cursor` stood the last time the scene was written. Comparing the
    /// two answers "are there unsaved changes" for free, and it answers it
    /// correctly across undo: undoing back to the saved state is not dirty,
    /// which a plain boolean flag would get wrong.
    saved_cursor: u32 = 0,
    open: ?struct { start: u32, label: []const u8 } = null,

    pub fn init(gpa: Allocator, world: *World, tree: *Hierarchy, reg: Registry) Document {
        return .{
            .gpa = gpa,
            .world = world,
            .tree = tree,
            .reg = reg,
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Document) void {
        self.to_entity.deinit(self.gpa);
        self.to_id.deinit(self.gpa);
        self.edits.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    // --- identity --------------------------------------------------------

    pub fn entityOf(self: *const Document, id: NodeId) ?Entity {
        if (id == .none) return null;
        return self.to_entity.get(id);
    }

    pub fn idOf(self: *const Document, e: Entity) NodeId {
        if (e == .none) return .none;
        return self.to_id.get(e) orelse .none;
    }

    fn require(self: *const Document, id: NodeId) Error!Entity {
        return self.entityOf(id) orelse error.UnknownNode;
    }

    fn bind(self: *Document, id: NodeId, e: Entity) Allocator.Error!void {
        try self.to_entity.put(self.gpa, id, e);
        try self.to_id.put(self.gpa, e, id);
    }

    fn unbind(self: *Document, id: NodeId) void {
        if (self.to_entity.fetchRemove(id)) |kv| {
            _ = self.to_id.remove(kv.value);
        }
    }

    fn freshId(self: *Document) NodeId {
        const id: NodeId = @enumFromInt(self.next_id);
        self.next_id += 1;
        return id;
    }

    /// Registers an already-existing entity tree, so a scene loaded from disk
    /// can be edited. Pre-order, matching the serialisation order.
    pub fn adopt(self: *Document, root: Entity) Allocator.Error!NodeId {
        const id = self.freshId();
        try self.bind(id, root);

        var child = (self.world.get(Node, root) orelse return id).first_child;
        while (child != .none) {
            _ = try self.adopt(child);
            child = self.world.get(Node, child).?.next_sibling;
        }
        return id;
    }

    // --- history ---------------------------------------------------------

    pub fn canUndo(self: *const Document) bool {
        return self.cursor > 0;
    }

    pub fn canRedo(self: *const Document) bool {
        return self.cursor < self.groups.items.len;
    }

    /// Label of the action `undo` would reverse.
    /// Whether there are edits the file does not have.
    pub fn isDirty(self: *const Document) bool {
        return self.cursor != self.saved_cursor;
    }

    /// Records that the current state is what is on disk.
    pub fn markSaved(self: *Document) void {
        self.saved_cursor = self.cursor;
    }

    pub fn undoLabel(self: *const Document) ?[]const u8 {
        if (!self.canUndo()) return null;
        return self.groups.items[self.cursor - 1].label;
    }

    pub fn redoLabel(self: *const Document) ?[]const u8 {
        if (!self.canRedo()) return null;
        return self.groups.items[self.cursor].label;
    }

    /// Opens a group. Every mutation until `commit` becomes one undo step.
    pub fn begin(self: *Document, label: []const u8) void {
        std.debug.assert(self.open == null);
        self.dropRedo();
        self.open = .{ .start = @intCast(self.edits.items.len), .label = label };
    }

    pub fn commit(self: *Document) Allocator.Error!void {
        const open = self.open.?;
        self.open = null;
        if (self.edits.items.len == open.start) return; // nothing happened
        try self.groups.append(self.gpa, .{
            .start = open.start,
            .end = @intCast(self.edits.items.len),
            .label = open.label,
        });
        self.cursor = @intCast(self.groups.items.len);
    }

    pub fn undo(self: *Document) Error!void {
        std.debug.assert(self.open == null);
        if (!self.canUndo()) return;

        const group = self.groups.items[self.cursor - 1];
        var i = group.end;
        while (i > group.start) {
            i -= 1;
            try self.applyInverse(i);
        }
        self.cursor -= 1;
    }

    pub fn redo(self: *Document) Error!void {
        std.debug.assert(self.open == null);
        if (!self.canRedo()) return;

        const group = self.groups.items[self.cursor];
        var i = group.start;
        while (i < group.end) : (i += 1) {
            try self.applyForward(i);
        }
        self.cursor += 1;
    }

    /// A new edit invalidates everything that was undone: the future it would
    /// have replayed into no longer exists.
    fn dropRedo(self: *Document) void {
        if (self.cursor == self.groups.items.len) return;
        const cut = self.groups.items[self.cursor].start;
        self.edits.shrinkRetainingCapacity(cut);
        self.groups.shrinkRetainingCapacity(self.cursor);
    }

    fn push(self: *Document, edit: Edit, label: []const u8) Allocator.Error!void {
        if (self.open == null) {
            self.dropRedo();
            try self.edits.append(self.gpa, edit);
            try self.groups.append(self.gpa, .{
                .start = @intCast(self.edits.items.len - 1),
                .end = @intCast(self.edits.items.len),
                .label = label,
            });
            self.cursor = @intCast(self.groups.items.len);
            return;
        }
        try self.edits.append(self.gpa, edit);
    }

    // --- mutations -------------------------------------------------------

    pub fn createNode(
        self: *Document,
        parent: NodeId,
        before: NodeId,
        type_name: []const u8,
        name: []const u8,
    ) Error!NodeId {
        const id = self.freshId();
        const a = self.arena.allocator();

        try self.spawn(id, parent, before, try a.dupe(u8, type_name), try a.dupe(u8, name));
        try self.push(.{ .existence = .{
            .id = id,
            .parent = parent,
            .before = before,
            .creates = true,
        } }, "Create Node");
        return id;
    }

    pub fn deleteNode(self: *Document, id: NodeId) Error!void {
        const e = try self.require(id);
        const node = self.world.get(Node, e) orelse return error.UnknownNode;

        const parent = self.idOf(node.parent);
        const before = self.idOf(node.next_sibling);

        var edit: Existence = .{
            .id = id,
            .parent = parent,
            .before = before,
            .creates = false,
        };
        try self.detach(&edit);
        try self.push(.{ .existence = edit }, "Delete Node");
    }

    pub fn reparent(self: *Document, id: NodeId, new_parent: NodeId, before: NodeId) Error!void {
        const e = try self.require(id);
        const node = self.world.get(Node, e) orelse return error.UnknownNode;

        const from_parent = self.idOf(node.parent);
        const from_before = self.idOf(node.next_sibling);

        try self.applyReparent(id, new_parent, before);
        try self.push(.{ .reparent = .{
            .id = id,
            .from_parent = from_parent,
            .from_before = from_before,
            .to_parent = new_parent,
            .to_before = before,
        } }, "Move Node");
    }

    pub fn rename(self: *Document, id: NodeId, name: []const u8) Error!void {
        const e = try self.require(id);
        const current = self.world.get(Name, e) orelse return error.UnknownNode;

        const from = current.text;
        const to = try self.arena.allocator().dupe(u8, name);
        current.text = to;

        try self.push(.{ .rename = .{ .id = id, .from = from, .to = to } }, "Rename Node");
    }

    pub fn setField(
        self: *Document,
        id: NodeId,
        component: []const u8,
        field: []const u8,
        value: Value,
    ) Error!void {
        const e = try self.require(id);
        const info = self.reg.component(component) orelse return error.UnknownComponent;
        const index = info.fieldIndex(field) orelse return error.UnknownField;
        if (info.fields[index].kind.isReference()) return error.BadValue;

        const from = info.getField(self.world, e, index) catch return error.UnknownComponent;
        const to = try self.own(value);
        info.setField(self.world, e, index, to) catch return error.BadValue;

        try self.push(.{ .set_field = .{
            .id = id,
            .component = info,
            .field = @intCast(index),
            .from = try self.own(from),
            .to = to,
        } }, "Set Property");
    }

    pub fn setReference(
        self: *Document,
        id: NodeId,
        component: []const u8,
        field: []const u8,
        target: NodeId,
    ) Error!void {
        const e = try self.require(id);
        const info = self.reg.component(component) orelse return error.UnknownComponent;
        const index = info.fieldIndex(field) orelse return error.UnknownField;
        if (!info.fields[index].kind.isReference()) return error.BadValue;

        const previous = info.getEntityField(self.world, e, index) catch return error.UnknownComponent;
        const target_entity = if (target == .none) Entity.none else try self.require(target);
        info.setEntityField(self.world, e, index, target_entity) catch return error.BadValue;

        try self.push(.{ .set_reference = .{
            .id = id,
            .component = info,
            .field = @intCast(index),
            .from = self.idOf(previous),
            .to = target,
        } }, "Set Reference");
    }

    pub fn addComponent(self: *Document, id: NodeId, component: []const u8) Error!void {
        const e = try self.require(id);
        const info = self.reg.component(component) orelse return error.UnknownComponent;
        if (info.has(self.world, e)) return;

        try info.addDefault(self.world, e);
        try self.push(.{ .add_component = .{ .id = id, .component = info } }, "Add Component");
    }

    pub fn removeComponent(self: *Document, id: NodeId, component: []const u8) Error!void {
        const e = try self.require(id);
        const info = self.reg.component(component) orelse return error.UnknownComponent;
        if (!info.has(self.world, e)) return;

        const snapshot = info.snapshot(self.world, e, self.arena.allocator()) catch
            return error.UnknownComponent;
        _ = info.remove(self.world, e);

        try self.push(.{ .remove_component = .{
            .id = id,
            .component = info,
            .snapshot = snapshot,
        } }, "Remove Component");
    }

    // --- applying --------------------------------------------------------

    fn applyForward(self: *Document, index: u32) Error!void {
        const edit = &self.edits.items[index];
        switch (edit.*) {
            .rename => |r| (self.world.get(Name, try self.require(r.id)) orelse
                return error.UnknownNode).text = r.to,

            .set_field => |f| f.component.setField(
                self.world,
                try self.require(f.id),
                f.field,
                f.to,
            ) catch return error.BadValue,

            .set_reference => |r| {
                const target = if (r.to == .none) Entity.none else try self.require(r.to);
                r.component.setEntityField(self.world, try self.require(r.id), r.field, target) catch
                    return error.BadValue;
            },

            .add_component => |c| try c.component.addDefault(self.world, try self.require(c.id)),

            .remove_component => |c| _ = c.component.remove(self.world, try self.require(c.id)),

            .reparent => |r| try self.applyReparent(r.id, r.to_parent, r.to_before),

            .existence => |*x| if (x.creates) try self.restore(x) else try self.detach(x),
        }
    }

    fn applyInverse(self: *Document, index: u32) Error!void {
        const edit = &self.edits.items[index];
        switch (edit.*) {
            .rename => |r| (self.world.get(Name, try self.require(r.id)) orelse
                return error.UnknownNode).text = r.from,

            .set_field => |f| f.component.setField(
                self.world,
                try self.require(f.id),
                f.field,
                f.from,
            ) catch return error.BadValue,

            .set_reference => |r| {
                const target = if (r.from == .none) Entity.none else try self.require(r.from);
                r.component.setEntityField(self.world, try self.require(r.id), r.field, target) catch
                    return error.BadValue;
            },

            .add_component => |c| _ = c.component.remove(self.world, try self.require(c.id)),

            .remove_component => |c| try c.component.restore(
                self.world,
                try self.require(c.id),
                c.snapshot,
            ),

            .reparent => |r| try self.applyReparent(r.id, r.from_parent, r.from_before),

            .existence => |*x| if (x.creates) try self.detach(x) else try self.restore(x),
        }
    }

    fn applyReparent(self: *Document, id: NodeId, parent: NodeId, before: NodeId) Error!void {
        const e = try self.require(id);
        const parent_entity = if (parent == .none) Entity.none else try self.require(parent);
        const before_entity = if (before == .none) Entity.none else try self.require(before);

        self.tree.setParentBefore(self.world, e, parent_entity, before_entity) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IllegalMove,
        };
    }

    // --- node existence --------------------------------------------------

    fn spawn(
        self: *Document,
        id: NodeId,
        parent: NodeId,
        before: NodeId,
        type_name: []const u8,
        name: []const u8,
    ) Error!void {
        const e = try self.world.create();
        try self.tree.addRoot(self.world, e);
        _ = try self.world.add(e, Name{ .text = name, .type_name = type_name });
        try self.bind(id, e);

        if (parent != .none) {
            try self.applyReparent(id, parent, before);
        }

        if (self.reg.nodeType(type_name)) |node_type| {
            for (node_type.components) |component_name| {
                try self.reg.component(component_name).?.addDefault(self.world, e);
            }
        }
    }

    /// Serialises the subtree (once) and destroys it, releasing its IDs.
    fn detach(self: *Document, edit: *Existence) Error!void {
        const e = try self.require(edit.id);
        const a = self.arena.allocator();

        if (edit.source.len == 0) {
            var writer: std.Io.Writer.Allocating = .init(self.gpa);
            defer writer.deinit();
            loader.save(self.gpa, self.world, self.reg, e, &writer.writer) catch
                return error.RestoreFailed;
            edit.source = try a.dupe(u8, writer.written());

            var ids: std.ArrayList(NodeId) = .empty;
            defer ids.deinit(self.gpa);
            try self.collectIds(e, &ids);
            edit.ids = try a.dupe(NodeId, ids.items);
        }

        for (edit.ids) |id| self.unbind(id);
        self.tree.destroy(self.world, e);
    }

    /// Reloads a detached subtree and rebinds its IDs to the new entities.
    fn restore(self: *Document, edit: *const Existence) Error!void {
        const parent_entity = if (edit.parent == .none) Entity.none else try self.require(edit.parent);
        const before_entity = if (edit.before == .none) Entity.none else try self.require(edit.before);

        var created: std.ArrayList(Entity) = .empty;
        defer created.deinit(self.gpa);

        var diag: format.Diagnostic = .{};
        var scene = loader.loadSourceWithOptions(
            self.gpa,
            self.world,
            self.tree,
            self.reg,
            edit.source,
            .{
                .parent = parent_entity,
                .before = before_entity,
                .created = &created,
                .created_gpa = self.gpa,
                .sources = self.sources,
            },
            &diag,
        ) catch return error.RestoreFailed;
        // The scene's own arena holds the restored names, and those have to
        // outlive it, so they move into the document's arena instead.
        defer scene.deinit(self.gpa);

        if (created.items.len != edit.ids.len) return error.RestoreFailed;

        const a = self.arena.allocator();
        for (edit.ids, created.items) |id, e| {
            const name = self.world.get(Name, e) orelse return error.RestoreFailed;
            name.text = try a.dupe(u8, name.text);
            name.type_name = try a.dupe(u8, name.type_name);
            try self.bind(id, e);
        }
    }

    /// Pre-order, matching the order `saveDocument` writes sections in.
    fn collectIds(self: *Document, e: Entity, out: *std.ArrayList(NodeId)) Allocator.Error!void {
        try out.append(self.gpa, self.idOf(e));

        var child = (self.world.get(Node, e) orelse return).first_child;
        while (child != .none) {
            try self.collectIds(child, out);
            child = self.world.get(Node, child).?.next_sibling;
        }
    }

    /// Copies a value's borrowed bytes into the arena, so a history entry
    /// cannot outlive the string it points at.
    fn own(self: *Document, v: Value) Allocator.Error!Value {
        return switch (v) {
            .string => |s| .{ .string = try self.arena.allocator().dupe(u8, s) },
            .path => |p| .{ .path = try self.arena.allocator().dupe(u8, p) },
            else => v,
        };
    }
};

const testing = std.testing;

const Sprite = struct {
    frame: u16 = 0,
    visible: bool = true,
};

const Label = struct {
    text: []const u8 = "",
};

const Follow = struct {
    target: Entity = .none,
};

const Transform2D = strata.Transform2D;

const test_registry: Registry = .init(
    .{ Transform2D, Sprite, Label, Follow },
    &.{
        .{ .name = "Node", .components = &.{} },
        .{ .name = "Node2D", .components = &.{"transform2d"} },
        .{ .name = "Sprite2D", .components = &.{ "transform2d", "sprite" } },
    },
);

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    doc: Document,
    gpa: Allocator,

    fn init(gpa: Allocator) !*Fixture {
        const self = try gpa.create(Fixture);
        self.* = .{
            .world = .init(gpa),
            .tree = .empty,
            .doc = undefined,
            .gpa = gpa,
        };
        self.doc = .init(gpa, &self.world, &self.tree, test_registry);
        return self;
    }

    fn deinit(self: *Fixture) void {
        const gpa = self.gpa;
        self.doc.deinit();
        self.tree.deinit(gpa);
        self.world.deinit();
        gpa.destroy(self);
    }

    fn root(self: *Fixture) !NodeId {
        return self.doc.createNode(.none, .none, "Node2D", "Root");
    }

    fn nameOf(self: *Fixture, id: NodeId) []const u8 {
        return self.world.get(Name, self.doc.entityOf(id).?).?.text;
    }

    fn childNames(self: *Fixture, id: NodeId, buf: [][]const u8) [][]const u8 {
        var n: usize = 0;
        var child = self.world.get(Node, self.doc.entityOf(id).?).?.first_child;
        while (child != .none) : (n += 1) {
            buf[n] = self.world.get(Name, child).?.text;
            child = self.world.get(Node, child).?.next_sibling;
        }
        return buf[0..n];
    }

    fn check(self: *Fixture) !void {
        try Hierarchy.checkInvariants(&self.world);
    }
};

test "creating a node is undoable" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    try testing.expect(f.doc.entityOf(root) != null);
    try testing.expect(f.world.has(Transform2D, f.doc.entityOf(root).?));

    try f.doc.undo();
    try testing.expect(f.doc.entityOf(root) == null);
    try testing.expectEqual(@as(usize, 0), f.world.count(Node));

    try f.doc.redo();
    try testing.expect(f.doc.entityOf(root) != null);
    try testing.expectEqualStrings("Root", f.nameOf(root));
    try testing.expect(f.world.has(Transform2D, f.doc.entityOf(root).?));
    try f.check();
}

test "a NodeId survives undo and redo even though the entity does not" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const child = try f.doc.createNode(root, .none, "Sprite2D", "Player");
    const first_entity = f.doc.entityOf(child).?;

    try f.doc.undo(); // destroys the child
    try f.doc.redo(); // recreates it

    const second_entity = f.doc.entityOf(child).?;
    // The handle is genuinely different — generational handles never come
    // back — but the NodeId still names the node. That indirection is what
    // keeps later history entries valid.
    try testing.expect(first_entity != second_entity);
    try testing.expect(!f.world.isAlive(first_entity));
    try testing.expect(f.world.isAlive(second_entity));
    try testing.expectEqual(child, f.doc.idOf(second_entity));
    try f.check();
}

test "history entries stay valid across a create undo and redo" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const child = try f.doc.createNode(root, .none, "Sprite2D", "Player");
    try f.doc.setField(child, "sprite", "frame", .{ .int = 7 });
    try f.doc.rename(child, "Hero");

    // Wind all the way back, then all the way forward. Every entry after the
    // create refers to an entity that no longer exists at rewind time, and has
    // to bind to a new one on the way forward.
    try f.doc.undo(); // rename
    try f.doc.undo(); // frame
    try f.doc.undo(); // create child
    try f.doc.undo(); // create root
    try testing.expectEqual(@as(usize, 0), f.world.count(Node));

    try f.doc.redo();
    try f.doc.redo();
    try f.doc.redo();
    try f.doc.redo();

    try testing.expectEqualStrings("Hero", f.nameOf(child));
    try testing.expectEqual(@as(u16, 7), f.world.get(Sprite, f.doc.entityOf(child).?).?.frame);
    try f.check();
}

test "deleting a node restores its whole subtree" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const branch = try f.doc.createNode(root, .none, "Node2D", "Branch");
    const leaf = try f.doc.createNode(branch, .none, "Sprite2D", "Leaf");
    const deep = try f.doc.createNode(leaf, .none, "Node", "Deep");

    try f.doc.setField(leaf, "sprite", "frame", .{ .int = 4 });
    try f.doc.setField(branch, "transform2d", "position", .tuple2(3, 9));

    try f.doc.deleteNode(branch);
    try testing.expect(f.doc.entityOf(branch) == null);
    try testing.expect(f.doc.entityOf(leaf) == null);
    try testing.expect(f.doc.entityOf(deep) == null);
    try testing.expectEqual(@as(usize, 1), f.world.count(Node));

    try f.doc.undo();

    // Structure, names, and property values all come back.
    try testing.expectEqualStrings("Branch", f.nameOf(branch));
    try testing.expectEqualStrings("Leaf", f.nameOf(leaf));
    try testing.expectEqualStrings("Deep", f.nameOf(deep));
    try testing.expectEqual(
        f.doc.entityOf(branch).?,
        f.world.get(Node, f.doc.entityOf(leaf).?).?.parent,
    );
    try testing.expectEqual(
        f.doc.entityOf(leaf).?,
        f.world.get(Node, f.doc.entityOf(deep).?).?.parent,
    );
    try testing.expectEqual(@as(u16, 4), f.world.get(Sprite, f.doc.entityOf(leaf).?).?.frame);
    try testing.expectEqual(@as(f32, 9), f.world.get(Transform2D, f.doc.entityOf(branch).?).?.position.y);
    try f.check();
}

test "undoing a delete puts the node back in its old sibling position" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    _ = try f.doc.createNode(root, .none, "Node", "A");
    const middle = try f.doc.createNode(root, .none, "Node", "B");
    _ = try f.doc.createNode(root, .none, "Node", "C");

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "B", "C" }), f.childNames(root, &buf));

    try f.doc.deleteNode(middle);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "C" }), f.childNames(root, &buf));

    // Appending would give A, C, B. Sibling order is authoring data, so undo
    // has to restore the exact slot.
    try f.doc.undo();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "B", "C" }), f.childNames(root, &buf));
    try f.check();
}

test "reparenting is undoable, position included" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const a = try f.doc.createNode(root, .none, "Node", "A");
    const b = try f.doc.createNode(root, .none, "Node", "B");
    const c = try f.doc.createNode(root, .none, "Node", "C");
    const target = try f.doc.createNode(root, .none, "Node", "Target");

    var buf: [8][]const u8 = undefined;
    try f.doc.reparent(b, target, .none);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "C", "Target" }), f.childNames(root, &buf));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"B"}), f.childNames(target, &buf));

    try f.doc.undo();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "B", "C", "Target" }), f.childNames(root, &buf));

    try f.doc.redo();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "C", "Target" }), f.childNames(root, &buf));
    _ = a;
    _ = c;
    try f.check();
}

test "an illegal reparent is refused and records nothing" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const child = try f.doc.createNode(root, .none, "Node", "Child");

    try testing.expectError(error.IllegalMove, f.doc.reparent(root, child, .none));
    try testing.expectEqualStrings("Create Node", f.doc.undoLabel().?);
    try testing.expectEqual(.none, f.world.get(Node, f.doc.entityOf(root).?).?.parent);
    try f.check();
}

test "property edits undo to the previous value" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Sprite2D", "Root");
    const e = f.doc.entityOf(root).?;

    try f.doc.setField(root, "sprite", "frame", .{ .int = 1 });
    try f.doc.setField(root, "sprite", "frame", .{ .int = 2 });
    try f.doc.setField(root, "sprite", "frame", .{ .int = 3 });
    try testing.expectEqual(@as(u16, 3), f.world.get(Sprite, e).?.frame);

    try f.doc.undo();
    try testing.expectEqual(@as(u16, 2), f.world.get(Sprite, e).?.frame);
    try f.doc.undo();
    try testing.expectEqual(@as(u16, 1), f.world.get(Sprite, e).?.frame);
    try f.doc.undo();
    try testing.expectEqual(@as(u16, 0), f.world.get(Sprite, e).?.frame);

    try f.doc.redo();
    try f.doc.redo();
    try f.doc.redo();
    try testing.expectEqual(@as(u16, 3), f.world.get(Sprite, e).?.frame);
}

test "string properties survive their source going away" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node", "Root");
    try f.doc.addComponent(root, "label");

    {
        const scratch = try testing.allocator.dupe(u8, "temporary");
        defer testing.allocator.free(scratch);
        try f.doc.setField(root, "label", "text", .{ .string = scratch });
    }

    try testing.expectEqualStrings("temporary", f.world.get(Label, f.doc.entityOf(root).?).?.text);
    try f.doc.undo();
    try f.doc.redo();
    try testing.expectEqualStrings("temporary", f.world.get(Label, f.doc.entityOf(root).?).?.text);
}

test "component add and remove round-trip with their values" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Sprite2D", "Root");
    const e = f.doc.entityOf(root).?;

    try f.doc.setField(root, "sprite", "frame", .{ .int = 9 });
    try f.doc.setField(root, "sprite", "visible", .{ .bool = false });

    try f.doc.removeComponent(root, "sprite");
    try testing.expect(!f.world.has(Sprite, e));

    // The whole component comes back, not just the fields the registry
    // happens to expose.
    try f.doc.undo();
    try testing.expectEqual(@as(u16, 9), f.world.get(Sprite, e).?.frame);
    try testing.expectEqual(false, f.world.get(Sprite, e).?.visible);

    try f.doc.redo();
    try testing.expect(!f.world.has(Sprite, e));

    try f.doc.undo();
    try f.doc.addComponent(root, "label");
    try testing.expect(f.world.has(Label, e));
    try f.doc.undo();
    try testing.expect(!f.world.has(Label, e));
}

test "node references undo by id, not by handle" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const camera = try f.doc.createNode(root, .none, "Node", "Camera");
    const player = try f.doc.createNode(root, .none, "Node", "Player");
    try f.doc.addComponent(camera, "follow");

    try f.doc.setReference(camera, "follow", "target", player);
    try testing.expectEqual(
        f.doc.entityOf(player).?,
        f.world.get(Follow, f.doc.entityOf(camera).?).?.target,
    );

    try f.doc.setReference(camera, "follow", "target", .none);
    try testing.expectEqual(Entity.none, f.world.get(Follow, f.doc.entityOf(camera).?).?.target);

    try f.doc.undo();
    try testing.expectEqual(
        f.doc.entityOf(player).?,
        f.world.get(Follow, f.doc.entityOf(camera).?).?.target,
    );
}

test "a group is one undo step" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Sprite2D", "Root");
    const e = f.doc.entityOf(root).?;

    f.doc.begin("Drag");
    try f.doc.setField(root, "transform2d", "position", .tuple2(1, 1));
    try f.doc.setField(root, "transform2d", "rotation", .{ .float = 0.5 });
    try f.doc.setField(root, "sprite", "frame", .{ .int = 2 });
    try f.doc.commit();

    try testing.expectEqualStrings("Drag", f.doc.undoLabel().?);

    try f.doc.undo();
    try testing.expectEqual(@as(f32, 0), f.world.get(Transform2D, e).?.position.x);
    try testing.expectEqual(@as(f32, 0), f.world.get(Transform2D, e).?.rotation);
    try testing.expectEqual(@as(u16, 0), f.world.get(Sprite, e).?.frame);

    try f.doc.redo();
    try testing.expectEqual(@as(f32, 1), f.world.get(Transform2D, e).?.position.x);
    try testing.expectEqual(@as(u16, 2), f.world.get(Sprite, e).?.frame);
}

test "an empty group records nothing" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    _ = try f.doc.createNode(.none, .none, "Node", "Root");
    f.doc.begin("Nothing");
    try f.doc.commit();

    try testing.expectEqualStrings("Create Node", f.doc.undoLabel().?);
    try testing.expect(!f.doc.canRedo());
}

test "a new edit discards the redo range" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Sprite2D", "Root");
    try f.doc.setField(root, "sprite", "frame", .{ .int = 1 });
    try f.doc.setField(root, "sprite", "frame", .{ .int = 2 });

    try f.doc.undo();
    try f.doc.undo();
    try testing.expect(f.doc.canRedo());

    try f.doc.setField(root, "sprite", "frame", .{ .int = 99 });
    try testing.expect(!f.doc.canRedo());
    try testing.expectEqual(@as(u16, 99), f.world.get(Sprite, f.doc.entityOf(root).?).?.frame);

    try f.doc.undo();
    try testing.expectEqual(@as(u16, 0), f.world.get(Sprite, f.doc.entityOf(root).?).?.frame);
    try testing.expect(!f.doc.canUndo() or f.doc.undoLabel() != null);
}

test "undo and redo at the ends are no-ops" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    try testing.expect(!f.doc.canUndo());
    try testing.expect(!f.doc.canRedo());
    try f.doc.undo();
    try f.doc.redo();

    _ = try f.doc.createNode(.none, .none, "Node", "Root");
    try f.doc.undo();
    try f.doc.undo();
    try testing.expect(!f.doc.canUndo());
}

test "a long mixed history winds all the way back and forward" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.root();
    const a = try f.doc.createNode(root, .none, "Sprite2D", "A");
    const b = try f.doc.createNode(root, .none, "Node2D", "B");
    const c = try f.doc.createNode(a, .none, "Node", "C");

    try f.doc.setField(a, "sprite", "frame", .{ .int = 5 });
    try f.doc.reparent(c, b, .none);
    try f.doc.rename(b, "Bee");
    try f.doc.addComponent(b, "label");
    try f.doc.deleteNode(a);
    try f.doc.setField(b, "transform2d", "position", .tuple2(7, 8));

    const depth = f.doc.groups.items.len;
    try testing.expectEqual(@as(usize, 10), depth);

    for (0..depth) |_| try f.doc.undo();
    try testing.expect(!f.doc.canUndo());
    try testing.expectEqual(@as(usize, 0), f.world.count(Node));
    try f.check();

    for (0..depth) |_| try f.doc.redo();
    try testing.expect(!f.doc.canRedo());

    try testing.expectEqualStrings("Bee", f.nameOf(b));
    try testing.expect(f.doc.entityOf(a) == null);
    try testing.expectEqual(
        f.doc.entityOf(b).?,
        f.world.get(Node, f.doc.entityOf(c).?).?.parent,
    );
    try testing.expectEqual(@as(f32, 8), f.world.get(Transform2D, f.doc.entityOf(b).?).?.position.y);
    try f.check();

    // And once more, to catch state that only survives a single cycle.
    for (0..depth) |_| try f.doc.undo();
    for (0..depth) |_| try f.doc.redo();
    try testing.expectEqualStrings("Bee", f.nameOf(b));
    try f.check();
}

test "adopting a loaded scene makes it editable" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    var diag: format.Diagnostic = .{};
    var scene = try strata.scene.loadSource(testing.allocator, &f.world, &f.tree, test_registry,
        \\[node type="Node2D" name="Root"]
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\sprite/frame = 2
    , &diag);
    defer scene.deinit(testing.allocator);

    const root = try f.doc.adopt(scene.root);
    try testing.expectEqual(scene.root, f.doc.entityOf(root).?);

    const player_id = f.doc.idOf(scene.find("Player").?);
    try testing.expect(player_id != .none);

    try f.doc.setField(player_id, "sprite", "frame", .{ .int = 8 });
    try testing.expectEqual(@as(u16, 8), f.world.get(Sprite, scene.find("Player").?).?.frame);
    try f.doc.undo();
    try testing.expectEqual(@as(u16, 2), f.world.get(Sprite, scene.find("Player").?).?.frame);
}
