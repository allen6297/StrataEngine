//! The editor's dvui frame: scene tree on the left, inspector on the right.
//!
//! Nothing here touches the world directly. Every change goes through
//! `Document`, which is what makes all of it undoable — that was the point of
//! building the history before the UI that drives it.
//!
//! The inspector is generic: it walks the component registry's field table and
//! picks a widget per field kind. Adding a component to the engine makes it
//! appear here with no work, which is the payoff for the reflection layer.
//!
//! dvui is scaffolding. Once Strata's own UI nodes can host the editor this
//! file is what gets rewritten against them, so engine concepts stay on the
//! `Document` side of the line and dvui stays on this one.

const std = @import("std");
const Allocator = std.mem.Allocator;

const dvui = @import("dvui");
const strata = @import("Strata");

const document = @import("document.zig");
const Document = document.Document;
const NodeId = document.NodeId;

const Entity = strata.Entity;
const World = strata.World;
const Hierarchy = strata.Hierarchy;
const Node = strata.scene.Node;
const Name = strata.scene.path.Name;
const Registry = strata.scene.Registry;
const ComponentInfo = strata.scene.registry.ComponentInfo;
const FieldKind = strata.scene.registry.FieldKind;
const Value = strata.scene.Value;

const indent_per_level = 14;

/// dvui's theme has no caption font, only a body font to derive one from.
fn captionFont() dvui.Font {
    const body = dvui.themeGet().font_body;
    return body.withSize(body.size - 2);
}

pub const Editor = struct {
    gpa: Allocator,
    world: *World,
    tree: *Hierarchy,
    doc: *Document,

    root: NodeId = .none,
    selected: NodeId = .none,
    /// Tree rows the user has opened. Absent means collapsed.
    expanded: std.AutoHashMapUnmanaged(NodeId, void) = .empty,
    /// Reset every frame; holds label text and other throwaway strings.
    scratch: std.heap.ArenaAllocator,

    quit: bool = false,

    pub fn init(gpa: Allocator, world: *World, tree: *Hierarchy, doc: *Document) Editor {
        return .{
            .gpa = gpa,
            .world = world,
            .tree = tree,
            .doc = doc,
            .scratch = .init(gpa),
        };
    }

    pub fn deinit(self: *Editor) void {
        self.expanded.deinit(self.gpa);
        self.scratch.deinit();
        self.* = undefined;
    }

    pub fn expand(self: *Editor, id: NodeId) Allocator.Error!void {
        try self.expanded.put(self.gpa, id, {});
    }

    fn isExpanded(self: *const Editor, id: NodeId) bool {
        return self.expanded.contains(id);
    }

    fn toggle(self: *Editor, id: NodeId) void {
        if (self.expanded.remove(id)) return;
        self.expanded.put(self.gpa, id, {}) catch {};
    }
};

/// One frame of editor UI. Call between `dvui.Window.begin` and `end`.
pub fn frame(ed: *Editor) Allocator.Error!void {
    _ = ed.scratch.reset(.retain_capacity);

    var outer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true });
    defer outer.deinit();

    try toolbar(ed);

    var split = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    defer split.deinit();

    try treePanel(ed);
    try inspectorPanel(ed);
}

// --- toolbar -------------------------------------------------------------

fn toolbar(ed: *Editor) Allocator.Error!void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .margin = .all(4),
    });
    defer bar.deinit();

    if (dvui.button(@src(), "Add Node", .{}, .{})) {
        try addNode(ed);
    }

    const can_delete = ed.selected != .none and ed.selected != ed.root;
    if (dvui.button(@src(), "Delete", .{}, .{})) {
        if (can_delete) {
            const doomed = ed.selected;
            ed.selected = parentOf(ed, doomed);
            ed.doc.deleteNode(doomed) catch {};
        }
    }

    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    // Labelling the buttons with the action makes the history legible, which
    // is most of what an undo stack is for.
    const undo_label = if (ed.doc.undoLabel()) |l|
        try std.fmt.allocPrint(ed.scratch.allocator(), "Undo {s}", .{l})
    else
        "Undo";
    if (dvui.button(@src(), undo_label, .{}, .{})) {
        ed.doc.undo() catch {};
        try pruneSelection(ed);
    }

    const redo_label = if (ed.doc.redoLabel()) |l|
        try std.fmt.allocPrint(ed.scratch.allocator(), "Redo {s}", .{l})
    else
        "Redo";
    if (dvui.button(@src(), redo_label, .{}, .{})) {
        ed.doc.redo() catch {};
        try pruneSelection(ed);
    }
}

/// Undo can destroy the selected node. Walk up to something that still exists
/// rather than leaving the inspector pointed at a dead id.
fn pruneSelection(ed: *Editor) Allocator.Error!void {
    if (ed.selected != .none and ed.doc.entityOf(ed.selected) == null) {
        ed.selected = if (ed.doc.entityOf(ed.root) != null) ed.root else .none;
    }
}

fn parentOf(ed: *Editor, id: NodeId) NodeId {
    const e = ed.doc.entityOf(id) orelse return .none;
    const node = ed.world.get(Node, e) orelse return .none;
    return ed.doc.idOf(node.parent);
}

fn addNode(ed: *Editor) Allocator.Error!void {
    const parent = if (ed.selected != .none) ed.selected else ed.root;
    const type_name = "Node2D";

    const name = try std.fmt.allocPrint(ed.scratch.allocator(), "Node{d}", .{ed.doc.next_id});
    const created = ed.doc.createNode(parent, .none, type_name, name) catch return;

    if (parent != .none) try ed.expand(parent);
    ed.selected = created;
    if (ed.root == .none) ed.root = created;
}

// --- tree ----------------------------------------------------------------

fn treePanel(ed: *Editor) Allocator.Error!void {
    var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .vertical,
        .min_size_content = .{ .w = 240 },
        .background = true,
        .margin = .all(4),
    });
    defer panel.deinit();

    dvui.label(@src(), "Scene", .{}, .{ .font = dvui.themeGet().font_heading });

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    if (ed.root == .none) {
        dvui.label(@src(), "(empty — use Add Node)", .{}, .{});
        return;
    }
    try treeRow(ed, ed.root, 0);
}

fn treeRow(ed: *Editor, id: NodeId, depth: u32) Allocator.Error!void {
    const e = ed.doc.entityOf(id) orelse return;
    const node = ed.world.get(Node, e) orelse return;
    const name = ed.world.get(Name, e) orelse return;

    const has_children = node.first_child != .none;
    const open = ed.isExpanded(id);
    const selected = id == ed.selected;

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = @intFromEnum(id),
            .expand = .horizontal,
            .background = selected,
            .color_fill = if (selected) dvui.themeGet().highlight.fill else null,
            // Without this the root's expander is clipped by the panel edge.
            .padding = .{ .x = 4, .w = 4 },
        });
        defer row.deinit();

        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = @floatFromInt(depth * indent_per_level) } });

        if (has_children) {
            if (dvui.button(@src(), if (open) "v" else ">", .{}, .{
                .id_extra = @intFromEnum(id),
                .padding = .all(2),
                .margin = .{ .w = 2 },
            })) {
                ed.toggle(id);
            }
        } else {
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 16 } });
        }

        if (dvui.labelClick(@src(), "{s}", .{name.text}, .{}, .{
            .id_extra = @intFromEnum(id),
            .expand = .horizontal,
        })) {
            ed.selected = id;
        }

        dvui.label(@src(), "{s}", .{name.type_name}, .{
            .id_extra = @intFromEnum(id),
            .font = captionFont(),
            .gravity_x = 1.0,
        });
    }

    if (!open) return;
    var child = node.first_child;
    while (child != .none) {
        try treeRow(ed, ed.doc.idOf(child), depth + 1);
        child = (ed.world.get(Node, child) orelse return).next_sibling;
    }
}

// --- inspector -----------------------------------------------------------

fn inspectorPanel(ed: *Editor) Allocator.Error!void {
    var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .background = true,
        .margin = .all(4),
    });
    defer panel.deinit();

    dvui.label(@src(), "Inspector", .{}, .{ .font = dvui.themeGet().font_heading });

    const id = ed.selected;
    const e = ed.doc.entityOf(id) orelse {
        dvui.label(@src(), "(nothing selected)", .{}, .{});
        return;
    };

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    try nameSection(ed, id, e);

    for (ed.doc.reg.components) |*info| {
        if (!info.has(ed.world, e)) continue;
        try componentSection(ed, id, e, info);
    }

    try addComponentSection(ed, id, e);
}

fn nameSection(ed: *Editor, id: NodeId, e: Entity) Allocator.Error!void {
    const name = ed.world.get(Name, e) orelse return;

    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();

    dvui.label(@src(), "Name", .{}, .{ .min_size_content = .{ .w = 90 }, .gravity_y = 0.5 });

    var entry = dvui.textEntry(@src(), .{ .text = .{ .buffer_dynamic = .{
        .backing = &name_buffer,
        .allocator = ed.scratch.allocator(),
    } } }, .{ .expand = .horizontal, .id_extra = @intFromEnum(id) });

    // Seed from the model unless the user is mid-edit; dvui keeps the widget's
    // own text across frames, so only push when it actually differs.
    if (!entry.text_changed and !std.mem.eql(u8, entry.getText(), name.text)) {
        entry.textSet(name.text, false);
    }
    const typed = entry.getText();
    entry.deinit();

    if (typed.len > 0 and !std.mem.eql(u8, typed, name.text)) {
        ed.doc.rename(id, typed) catch {};
    }

    dvui.label(@src(), "{s}", .{name.type_name}, .{ .font = captionFont(), .gravity_y = 0.5 });
}

var name_buffer: []u8 = &.{};

fn componentSection(
    ed: *Editor,
    id: NodeId,
    e: Entity,
    info: *const ComponentInfo,
) Allocator.Error!void {
    _ = dvui.separator(@src(), .{
        .id_extra = componentKey(info),
        .expand = .horizontal,
        .margin = .{ .y = 6, .h = 4 },
    });

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = componentKey(info),
            .expand = .horizontal,
        });
        defer header.deinit();

        dvui.label(@src(), "{s}", .{info.name}, .{
            .id_extra = componentKey(info),
            .font = dvui.themeGet().font_heading,
        });
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        if (dvui.button(@src(), "Remove", .{}, .{
            .id_extra = componentKey(info),
            .padding = .all(2),
        })) {
            ed.doc.removeComponent(id, info.name) catch {};
            return;
        }
    }

    for (info.fields, 0..) |field, index| {
        try fieldRow(ed, id, e, info, field.name, field.kind, index);
    }
}

/// A stable per-(component, field) widget id. dvui identifies widgets by call
/// site plus this, so two components rendered from the same loop do not share
/// state.
fn componentKey(info: *const ComponentInfo) u64 {
    return std.hash.Wyhash.hash(0, info.name);
}

fn fieldKey(info: *const ComponentInfo, index: usize, lane: usize) u64 {
    return componentKey(info) *% 1000003 +% index *% 17 +% lane;
}

fn fieldRow(
    ed: *Editor,
    id: NodeId,
    e: Entity,
    info: *const ComponentInfo,
    field_name: []const u8,
    kind: FieldKind,
    index: usize,
) Allocator.Error!void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = fieldKey(info, index, 0),
        .expand = .horizontal,
        .margin = .{ .y = 1, .h = 1 },
    });
    defer row.deinit();

    dvui.label(@src(), "{s}", .{field_name}, .{
        .id_extra = fieldKey(info, index, 0),
        .min_size_content = .{ .w = 90 },
        .gravity_y = 0.5,
    });

    switch (kind) {
        .entity => try referenceField(ed, id, e, info, index),
        .bool => try boolField(ed, id, e, info, index),
        .string, .asset => try readOnlyField(ed, e, info, index),
        .int, .uint => try intField(ed, id, e, info, index),
        .float => try scalarField(ed, id, e, info, index),
        .vec2 => try tupleField(ed, id, e, info, index, 2),
        .vec3 => try tupleField(ed, id, e, info, index, 3),
        .quat => try tupleField(ed, id, e, info, index, 4),
    }
}

fn boolField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    var flag = current.bool;
    if (dvui.checkbox(@src(), &flag, null, .{ .id_extra = fieldKey(info, index, 1) })) {
        ed.doc.setField(id, info.name, info.fields[index].name, .{ .bool = flag }) catch {};
    }
}

fn intField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    var scratch = current.int;

    const result = dvui.textEntryNumber(@src(), i64, .{ .value = &scratch }, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
    });
    if (result.changed) {
        // Out-of-range for the field's width is rejected by the registry, which
        // leaves the model untouched and the widget showing what was typed.
        ed.doc.setField(id, info.name, info.fields[index].name, .{ .int = scratch }) catch {};
    }
}

fn scalarField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    var scratch: f64 = switch (current) {
        .float => |f| f,
        .int => |i| @floatFromInt(i),
        else => return,
    };

    const result = dvui.textEntryNumber(@src(), f64, .{ .value = &scratch }, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
    });
    if (result.changed) {
        ed.doc.setField(id, info.name, info.fields[index].name, .{ .float = scratch }) catch {};
    }
}

fn tupleField(
    ed: *Editor,
    id: NodeId,
    e: Entity,
    info: *const ComponentInfo,
    index: usize,
    arity: usize,
) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    if (current != .tuple or current.tuple.len != arity) return;

    var components: [4]f64 = current.tuple.items;
    var changed = false;

    for (0..arity) |lane| {
        var scratch = components[lane];
        const result = dvui.textEntryNumber(@src(), f64, .{ .value = &scratch }, .{
            .id_extra = fieldKey(info, index, lane + 1),
            .expand = .horizontal,
        });
        if (result.changed) {
            components[lane] = scratch;
            changed = true;
        }
    }

    if (changed) {
        ed.doc.setField(id, info.name, info.fields[index].name, .{
            .tuple = .init(components[0..arity]),
        }) catch {};
    }
}

fn referenceField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const target = info.getEntityField(ed.world, e, index) catch return;

    const text = if (target == .none)
        "(none)"
    else if (ed.world.get(Name, target)) |n| n.text else "(dangling)";

    dvui.label(@src(), "{s}", .{text}, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
        .gravity_y = 0.5,
    });

    // Picking a target needs drag-and-drop from the tree, which the tree does
    // not do yet. Clearing is the half that is well-defined today.
    if (target != .none) {
        if (dvui.button(@src(), "Clear", .{}, .{
            .id_extra = fieldKey(info, index, 2),
            .padding = .all(2),
        })) {
            ed.doc.setReference(id, info.name, info.fields[index].name, .none) catch {};
        }
    }
}

fn readOnlyField(ed: *Editor, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;

    var buffer: std.Io.Writer.Allocating = .init(ed.scratch.allocator());
    current.format(&buffer.writer) catch return;

    dvui.label(@src(), "{s}", .{buffer.written()}, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
        .gravity_y = 0.5,
    });
}

fn addComponentSection(ed: *Editor, id: NodeId, e: Entity) Allocator.Error!void {
    var missing: std.ArrayList([]const u8) = .empty;
    for (ed.doc.reg.components) |*info| {
        if (info.has(ed.world, e)) continue;
        try missing.append(ed.scratch.allocator(), info.name);
    }
    if (missing.items.len == 0) return;

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 8, .h = 4 } });

    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();

    dvui.label(@src(), "Add", .{}, .{ .min_size_content = .{ .w = 90 }, .gravity_y = 0.5 });

    var choice: usize = 0;
    if (dvui.dropdown(@src(), missing.items, .{ .choice = &choice }, .{}, .{ .expand = .horizontal })) {
        ed.doc.addComponent(id, missing.items[choice]) catch {};
    }
}
