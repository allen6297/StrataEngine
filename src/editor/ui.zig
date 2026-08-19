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
const layout_mod = @import("layout.zig");
const exporter = @import("export.zig");
const theme = @import("theme.zig");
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
const render = strata.render;
const render3d = strata.render3d;
const assets = strata.assets;
const Vec2 = strata.math.Vec2;

const indent_per_level = 14;

/// Fonts and their atlases, for drawing Label nodes in the viewport.
///
/// The editor has dvui's own fonts for its UI, but a Label in the scene has
/// to be drawn the way the game will draw it — through the engine's atlas —
/// or the editor would be showing something the runtime does not.
const FontCache = struct {
    const Entry = struct {
        size: u16,
        atlas: strata.text.Atlas,
        /// The atlas as RGBA. dvui caches textures by pointer, so this is
        /// rebuilt only when the glyph count changes.
        pixels: []u8 = &.{},
        glyphs: usize = 0,
        image: strata.assets.image.Image = .{ .width = 0, .height = 0, .pixels = &.{} },
    };

    gpa: Allocator,
    io: std.Io,
    font: ?strata.text.Font = null,
    bytes: ?[]u8 = null,
    loaded: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    next_id: u64 = 0xffff_ffff_8000_0000,

    fn deinit(self: *FontCache) void {
        for (self.entries.items) |*entry| {
            entry.atlas.deinit();
            if (entry.pixels.len > 0) self.gpa.free(entry.pixels);
        }
        self.entries.deinit(self.gpa);
        if (self.font) |*f| f.close();
        if (self.bytes) |b| self.gpa.free(b);
    }

    fn ensureFont(self: *FontCache) ?*strata.text.Font {
        if (self.font) |*f| return f;
        if (self.loaded) return null;
        self.loaded = true;

        const candidates = [_][]const u8{
            "art/font.ttf",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Helvetica.ttc",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        };
        for (candidates) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(32 << 20)) catch continue;
            const font = strata.text.Font.open(bytes) catch {
                self.gpa.free(bytes);
                continue;
            };
            self.bytes = bytes;
            self.font = font;
            return &self.font.?;
        }
        return null;
    }

    fn provider(self: *FontCache) render.Fonts {
        return .{ .ctx = self, .atlas = lookup };
    }

    fn lookup(ctx: ?*anyopaque, size: f32) ?*strata.text.Atlas {
        const self: *FontCache = @ptrCast(@alignCast(ctx.?));
        const font = self.ensureFont() orelse return null;

        const rounded: u16 = @intFromFloat(std.math.clamp(@round(size), 4, 256));
        for (self.entries.items) |*entry| {
            if (entry.size == rounded) return &entry.atlas;
        }

        const side: u16 = @max(256, rounded * 16);
        const atlas = strata.text.Atlas.init(
            self.gpa,
            font,
            @floatFromInt(rounded),
            @enumFromInt(self.next_id),
            side,
        ) catch return null;

        self.entries.append(self.gpa, .{ .size = rounded, .atlas = atlas }) catch {
            var owned = atlas;
            owned.deinit();
            return null;
        };
        self.next_id += 1;
        return &self.entries.items[self.entries.items.len - 1].atlas;
    }

    /// The pixels behind an atlas texture id, rebuilt when new glyphs have
    /// appeared since the last frame.
    fn image(self: *FontCache, id: strata.assets.AssetId) ?*const strata.assets.image.Image {
        for (self.entries.items) |*entry| {
            if (entry.atlas.texture != id) continue;

            const count = entry.atlas.glyphs.count();
            if (count != entry.glyphs or entry.pixels.len == 0) {
                const pixels = entry.atlas.rgba(self.gpa) catch return null;
                if (entry.pixels.len > 0) self.gpa.free(entry.pixels);
                entry.pixels = pixels;
                entry.glyphs = count;
                entry.image = .{
                    .width = entry.atlas.width,
                    .height = entry.atlas.height,
                    .pixels = pixels,
                };
            }
            return &entry.image;
        }
        return null;
    }
};

/// What the central panel is showing.
///
/// Explicit rather than derived from scene content, which is what it was:
/// deriving it meant a 2D scene could never be looked at in the 3D view, and
/// there was nowhere to put a mode that is not a viewport at all.
pub const Mode = enum {
    two_d,
    three_d,
    script,

    fn label(self: Mode) []const u8 {
        return switch (self) {
            .two_d => "2D",
            .three_d => "3D",
            .script => "Script",
        };
    }

    /// What the scene suggests on open. A scene with meshes wants the 3D view;
    /// anything else is 2D. Only a starting point — the sidebar overrides it
    /// from then on.
    fn forScene(world: *const World) Mode {
        return if (world.count(render3d.MeshInstance3D) > 0) .three_d else .two_d;
    }
};

/// Which viewport a drag belongs to.
const Space = enum { two_d, three_d };

/// Which directions a viewport move is allowed in.
///
/// `z` only ever applies in the 3D viewport; a 2D scene has no third axis to
/// constrain to.
const Axis = enum { free, x, y, z };

/// The editor's 3D view: a camera on a sphere around a focus point.
///
/// Orbit rather than free-fly. A fly camera is better for walking a level and
/// worse for everything else an editor does, and it needs its own movement
/// keys — which would collide with the ones a game is being built around.
const Orbit = struct {
    focus: strata.math.Vec3 = .{},
    /// Radians. Yaw around world up, pitch away from the horizon.
    yaw: f32 = 0.6,
    pitch: f32 = 0.5,
    distance: f32 = 14,

    pub const min_pitch = -1.5;
    pub const max_pitch = 1.5;
    pub const min_distance = 0.5;
    pub const max_distance = 500;

    fn camera(self: Orbit) render3d.Camera3D {
        const cos_pitch = @cos(self.pitch);
        const offset: strata.math.Vec3 = .init(
            @sin(self.yaw) * cos_pitch,
            @sin(self.pitch),
            @cos(self.yaw) * cos_pitch,
        );
        return .{
            .position = self.focus.add(offset.scaled(self.distance)),
            .target = self.focus,
            .up = .init(0, 1, 0),
        };
    }
};

/// A triangle projected to screen space, ready to fill.
const Facet = struct {
    points: [3]Vec2,
    /// View-space depth of the centroid, for sorting.
    depth: f32,
    color: dvui.Color,
};

const ViewportDrag = struct {
    id: NodeId,
    /// Which viewport started this drag.
    ///
    /// Recorded rather than inferred from the node's components: a node may
    /// carry both transforms, and probing for one of them commits the wrong
    /// component — which undoes as a reset of a transform nobody touched.
    space: Space = .two_d,
    /// 3D equivalents of `start` and `grab`, used by the 3D viewport. Kept in
    /// the same struct because a drag is a drag; only one pair is meaningful
    /// at a time, decided by which viewport started it.
    start3d: strata.math.Vec3 = .{},
    grab3d: strata.math.Vec3 = .{},
    /// Local position when the drag began — the value undo restores.
    start: Vec2,
    /// World position of the pointer when the drag began, so the node does
    /// not jump to the cursor on the first motion event.
    grab: Vec2,
    axis: Axis,
    /// Set once the pointer has actually moved. A press that never moves is a
    /// selection, not a zero-length move nobody asked to undo.
    moved: bool = false,
};

/// Length of a gizmo axis handle, in screen pixels.
///
/// Screen rather than world, so the handles stay the same size at any zoom —
/// a gizmo that shrinks to nothing when you zoom out is unusable exactly when
/// you need it.
const gizmo_length = 56;
const gizmo_grab = 10;

/// Names this drag so a tree drag cannot be confused with any other dvui drag.
const drag_name = "strata.tree.node";

/// Where a drop lands relative to the row under the cursor. The top and bottom
/// bands reorder among siblings; the middle band reparents. That split is what
/// lets one gesture express both, which is why the hierarchy has an ordered
/// insert rather than only an append.
pub const DropZone = enum { before, into, after };

const DropTarget = struct {
    node: NodeId,
    zone: DropZone,
};

const RowRect = struct {
    node: NodeId,
    rect: dvui.Rect.Physical,
};

/// dvui's theme has no caption font, only a body font to derive one from.
fn captionFont() dvui.Font {
    const body = dvui.themeGet().font_body;
    return body.withSize(body.size - 2);
}

pub const Editor = struct {
    gpa: Allocator,
    io: std.Io,
    world: *World,
    tree: *Hierarchy,
    doc: *Document,
    /// Owned by the caller; dvui's dockspace mutates it as panels are dragged.
    layout: *dvui.DockingWidget.Layout.DockLayout,

    /// Where Save writes. Null until a scene has been opened or saved once.
    scene_path: ?[]const u8 = null,

    /// The scene currently open. Owns the strings its nodes borrow, so it has
    /// to outlive every entity in it — which is why switching scenes destroys
    /// the world before this is released, never after.
    scene: ?strata.scene.Scene = null,

    /// The project's files, for the Files panel.
    files: FileTree,
    /// A script chosen in the Files panel, which the script view prefers over
    /// the selected node's. Owned by `strings`.
    open_script: ?[]const u8 = null,
    /// Strings the editor must keep past the frame that made them.
    strings: std.heap.ArenaAllocator,

    /// Script sources by path, so the script view does not read a file every
    /// frame. Owned; both key and value.
    scripts: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// What the central panel shows. Seeded from the scene when one is opened.
    mode: Mode = .two_d,
    /// Whether `mode` has been set from the scene yet. A scene loads after the
    /// editor is constructed, so the seed cannot happen in `init`.
    mode_seeded: bool = false,

    /// Where the floating transport sat last frame, so viewport input can
    /// leave those pixels alone. One frame stale, which a bar that never moves
    /// will never notice.
    transport_rect: dvui.Rect.Physical = .{},

    /// The playtest, while one is running. Kept so it can be stopped — and so
    /// it gets reaped, which the fire-and-forget version never did.
    running: ?std.process.Child = null,

    root: NodeId = .none,
    selected: NodeId = .none,
    /// Tree rows the user has opened. Absent means collapsed.
    expanded: std.AutoHashMapUnmanaged(NodeId, void) = .empty,
    /// Inspector sections the user has folded away, by component key. Folded
    /// rather than unfolded, so a component is open until said otherwise —
    /// the opposite would hide every field of a freshly added component.
    folded: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Reset every frame; holds label text and other throwaway strings.
    scratch: std.heap.ArenaAllocator,
    /// Where the viewport is looking. Editor state, not scene state — it is
    /// not saved with the scene.
    camera: render.Camera2D = .{},
    draw_list: render.DrawList = .empty,
    draw_list_3d: render3d.DrawList3D = .empty,
    /// Control rectangles and their paint order, resolved against the viewport
    /// panel rather than the game window — which is what makes the editor a
    /// preview of the UI rather than a second layout of it.
    ui_layout: strata.ui.Layout = .empty,
    /// Where the 3D viewport is looking. Editor state, like `camera`.
    orbit: Orbit = .{},
    /// Triangles projected this frame, reused so a rebuild does not allocate.
    facets: std.ArrayList(Facet) = .empty,
    /// Resolves `instance="..."` when loading and, on save, re-reads each
    /// instanced scene so only overrides are written.
    scene_sources: strata.scene.instance.DirSources,
    /// Fonts for drawing Label nodes. Same shape as the runtime's, but it
    /// keeps the RGBA around too, because dvui takes pixels rather than a
    /// texture id.
    fonts: FontCache,
    /// Assets found under the project's art directory. Scanned once at
    /// startup, which is also what mints ids for anything not yet imported.
    library: assets.Library,
    /// Decoded pixels per asset, kept alive for the editor's lifetime because
    /// dvui's texture cache keys on the pointer.
    images: std.AutoHashMapUnmanaged(assets.AssetId, assets.image.Image) = .empty,
    /// Assets that failed to load. Remembered so a broken file is reported
    /// once rather than every frame.
    broken: std.AutoHashMapUnmanaged(assets.AssetId, void) = .empty,

    /// Backs the output panel. Not per-frame: messages have to outlive the
    /// frame that produced them.
    log_arena: std.heap.ArenaAllocator,
    messages: std.ArrayList([]const u8) = .empty,

    /// A node being moved in the viewport, and where it started. The start is
    /// kept so the whole drag becomes one undo entry rather than one per
    /// frame: the live value is written straight to the world, and the real
    /// edit is applied once on release.
    moving: ?ViewportDrag = null,

    /// Node being dragged, once the pointer has actually moved. Null while a
    /// press might still turn out to be a plain click.
    dragging: NodeId = .none,
    /// Row rectangles collected this frame, for hit-testing a drop.
    rows: std.ArrayList(RowRect) = .empty,
    /// Resolved at the end of a frame and drawn on the next one. Rows are laid
    /// out as the tree is walked, so the target is not known until the walk has
    /// finished; a frame of lag is invisible during a drag.
    drop: ?DropTarget = null,
    /// Set when the pointer is released mid-drag, resolved after the walk.
    drop_at: ?dvui.Point.Physical = null,

    /// Layout changes requested from the menu, applied after the dockspace
    /// walk: dvui treats the layout tree as immutable while it is open.
    pending_show: ?[]const u8 = null,
    pending_reset: bool = false,

    quit: bool = false,

    pub fn init(
        gpa: Allocator,
        io: std.Io,
        world: *World,
        tree: *Hierarchy,
        doc: *Document,
        layout: *dvui.DockingWidget.Layout.DockLayout,
    ) Editor {
        return .{
            .gpa = gpa,
            .io = io,
            .world = world,
            .tree = tree,
            .doc = doc,
            .layout = layout,
            .files = .init(gpa, io),
            .strings = .init(gpa),
            .fonts = .{ .gpa = gpa, .io = io },
            .scene_sources = .{ .io = io, .dir = .cwd() },
            .library = .init(gpa),
            .scratch = .init(gpa),
            .log_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Editor) void {
        self.expanded.deinit(self.gpa);
        self.folded.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.messages.deinit(self.gpa);
        self.draw_list.deinit(self.gpa);
        self.draw_list_3d.deinit(self.gpa);
        self.ui_layout.deinit(self.gpa);
        self.facets.deinit(self.gpa);
        var it = self.images.valueIterator();
        while (it.next()) |img| img.deinit();
        self.images.deinit(self.gpa);
        self.broken.deinit(self.gpa);
        // A playtest outliving the editor would be a stray window nobody owns.
        if (self.running != null) stopScene(self);
        if (self.scene) |*scene| scene.deinit(self.gpa);
        var scripts = self.scripts.iterator();
        while (scripts.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.scripts.deinit(self.gpa);
        self.files.deinit();
        self.strings.deinit();

        self.fonts.deinit();
        self.library.deinit();
        self.log_arena.deinit();
        self.scratch.deinit();
        self.* = undefined;
    }

    /// Imports everything under `dir`, minting ids for files that do not have
    /// one yet. Called once at startup: an id has to exist before a texture can
    /// be referenced from a scene.
    pub fn scanAssets(self: *Editor, dir: []const u8, rng: *std.Random) void {
        const result = assets.scan(&self.library, self.io, .cwd(), dir, rng) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                self.log("asset scan failed: {s}", .{@errorName(err)});
                return;
            },
        };
        if (result.imported > 0) self.log("imported {d} new asset(s)", .{result.imported});
    }

    /// Copies a string into storage that outlives the frame.
    fn keep(self: *Editor, text: []const u8) Allocator.Error![]const u8 {
        return self.strings.allocator().dupe(u8, text);
    }

    /// A script's source text, read once and kept.
    ///
    /// Cached because this is asked every frame the script view is open, and
    /// a file read per frame would be the most expensive thing the editor
    /// does for the least reason.
    fn scriptSource(self: *Editor, path: []const u8) ?[]const u8 {
        if (self.scripts.get(path)) |cached| return cached;

        const text = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            path,
            self.gpa,
            .limited(1 << 20),
        ) catch return null;

        const key = self.gpa.dupe(u8, path) catch {
            self.gpa.free(text);
            return null;
        };
        self.scripts.put(self.gpa, key, text) catch {
            self.gpa.free(key);
            self.gpa.free(text);
            return null;
        };
        return text;
    }

    /// Decoded pixels for an asset, loading it on first use.
    ///
    /// Null for anything that will not decode, so the caller can fall back to
    /// drawing an untextured quad rather than nothing at all.
    fn image(self: *Editor, id: assets.AssetId) ?*const assets.image.Image {
        if (self.images.getPtr(id)) |existing| return existing;
        if (self.broken.contains(id)) return null;

        const failed = blk: {
            const asset = self.library.find(id) orelse break :blk true;
            const bytes = std.Io.Dir.cwd().readFileAlloc(
                self.io,
                asset.path,
                self.gpa,
                .limited(64 << 20),
            ) catch break :blk true;
            defer self.gpa.free(bytes);

            const decoded = assets.image.decode(bytes) catch {
                self.log("{s}: {s}", .{ asset.path, assets.image.lastError() });
                break :blk true;
            };
            self.images.put(self.gpa, id, decoded) catch {
                var owned = decoded;
                owned.deinit();
                break :blk true;
            };
            break :blk false;
        };

        if (failed) {
            self.broken.put(self.gpa, id, {}) catch {};
            return null;
        }
        return self.images.getPtr(id);
    }

    /// Appends a line to the output panel. Silently drops the message if it
    /// cannot be stored — losing a log line must never take the editor down.
    pub fn log(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        // Bounded, so a long session cannot grow the arena without limit.
        if (self.messages.items.len >= 500) {
            self.messages.clearRetainingCapacity();
            _ = self.log_arena.reset(.retain_capacity);
        }
        const text = std.fmt.allocPrint(self.log_arena.allocator(), fmt, args) catch return;
        self.messages.append(self.gpa, text) catch {};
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

    fn toggleFold(self: *Editor, key: u64) void {
        if (self.folded.remove(key)) return;
        self.folded.put(self.gpa, key, {}) catch {};
    }
};

/// One frame of editor UI. Call between `dvui.Window.begin` and `end`.
pub fn frame(ed: *Editor) Allocator.Error!void {
    _ = ed.scratch.reset(.retain_capacity);

    // A scene loads after the editor is constructed, so the mode cannot be
    // seeded in init. Once only: after that the sidebar owns it.
    if (!ed.mode_seeded and ed.root != .none) {
        ed.mode = Mode.forScene(ed.world);
        ed.mode_seeded = true;
    }

    // Before anything asks whether a playtest is running, so a game closed by
    // its own window button flips the transport back within a frame.
    pollPlaytest(ed);

    var outer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true });
    defer outer.deinit();

    try toolbar(ed);

    // The sidebar sits beside the dockspace rather than inside it, so it
    // cannot be dragged, closed or resized away. A control for choosing what
    // the editor is doing should not itself be something you can lose.
    // Closed explicitly below, before the status bar: the bar spans the whole
    // window, and leaving it inside this row would make it a column beside
    // the dockspace instead.
    var body = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });

    try modeSidebar(ed);

    // dvui owns the docking: dragging tabs between panels, splitting, floating
    // and closing are all its behaviour. What is ours is which panels exist,
    // what they draw, and where the arrangement is kept between sessions.
    var dock = dvui.dockspace(@src(), .{
        .layout = ed.layout,
        .panelInfo = panelInfo,
        .panel_background = .{
            .background = true,
            .border = dvui.Rect.all(1),
            .margin = dvui.Rect.all(2),
        },
    }, .{ .expand = .both });
    // Closed explicitly below rather than by defer: the status bar has to be
    // laid out after the dockspace releases the space it claimed.
    while (dock.panel()) |panel| {
        defer panel.end();

        if (std.mem.eql(u8, panel.id, layout_mod.panel_scene)) {
            try treePanel(ed);
        } else if (std.mem.eql(u8, panel.id, layout_mod.panel_inspector)) {
            try inspectorPanel(ed);
        } else if (std.mem.eql(u8, panel.id, layout_mod.panel_viewport)) {
            try viewportPanel(ed);
        } else if (std.mem.eql(u8, panel.id, layout_mod.panel_output)) {
            try outputPanel(ed);
        } else if (std.mem.eql(u8, panel.id, layout_mod.panel_files)) {
            try filesPanel(ed);
        } else {
            dvui.label(@src(), "unknown panel '{s}'", .{panel.id}, .{});
        }
    }

    dock.deinit();
    body.deinit();
    try statusBar(ed);
}

/// A line along the bottom: what file this is, whether it is saved, and what
/// is selected.
///
/// The file name matters because the editor can be opened on any scene and
/// nothing else on screen says which. The unsaved marker matters because Play
/// saves silently and closing does not warn — until there is a confirmation
/// dialog, an honest indicator is the least this owes.
fn statusBar(ed: *Editor) Allocator.Error!void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .padding = .{ .x = 8, .w = 8, .y = 3, .h = 3 },
    });
    defer bar.deinit();

    const path = ed.scene_path orelse "(unsaved scene)";
    const dirty = ed.doc.isDirty();

    dvui.label(@src(), "{s}{s}", .{ path, if (dirty) " *" else "" }, .{
        .font = captionFont(),
        .color_text = if (dirty) theme.accent else theme.muted,
        .gravity_y = 0.5,
    });

    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    if (ed.doc.entityOf(ed.selected)) |e| {
        if (ed.world.get(Name, e)) |name| {
            dvui.label(@src(), "{s}  \u{2014}  {s}", .{ name.text, name.type_name }, .{
                .font = captionFont(),
                .color_text = theme.muted,
                .gravity_y = 0.5,
            });
        }
    } else {
        dvui.label(@src(), "nothing selected", .{}, .{
            .font = captionFont(),
            .color_text = theme.muted,
            .gravity_y = 0.5,
        });
    }

    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 16 } });

    dvui.label(@src(), "{d} nodes", .{ed.world.count(Node)}, .{
        .font = captionFont(),
        .color_text = theme.muted,
        .gravity_y = 0.5,
    });
}

fn panelInfo(id: dvui.DockingWidget.Layout.PanelId) dvui.DockingWidget.PanelInfo {
    return .{ .title = id, .closable = true };
}

// --- filesystem ----------------------------------------------------------

/// One entry in the project tree.
const FileEntry = struct {
    /// Path relative to the project root, which is also what a scene file
    /// would name it by.
    path: []const u8,
    /// Just the last component, for display.
    name: []const u8,
    depth: u16,
    directory: bool,
};

/// What the project looks like on disk.
///
/// Scanned on demand rather than every frame: walking a directory tree per
/// frame would be the most expensive thing the editor does, and a project's
/// files change on a human timescale. Refresh is a button, which is honest
/// about that rather than pretending to be live.
const FileTree = struct {
    gpa: Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(FileEntry) = .empty,
    scanned: bool = false,

    /// Directories that are never a project's own content. Walking them is
    /// slow and the result is noise — zig-pkg alone is tens of thousands of
    /// files.
    const skipped = [_][]const u8{
        ".git", ".zig-cache", "zig-out", "zig-pkg", "dist", ".DS_Store",
    };

    fn init(gpa: Allocator, io: std.Io) FileTree {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    fn deinit(self: *FileTree) void {
        self.entries.deinit(self.gpa);
        self.arena.deinit();
    }

    fn refresh(self: *FileTree) void {
        _ = self.arena.reset(.retain_capacity);
        self.entries.clearRetainingCapacity();
        self.scanned = true;

        self.walk(".", 0) catch {};

        // Directories before files, then alphabetically, so the shape of the
        // project is legible rather than in whatever order the OS returns.
        std.mem.sort(FileEntry, self.entries.items, {}, lessThan);
    }

    fn lessThan(_: void, a: FileEntry, b: FileEntry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn walk(self: *FileTree, path: []const u8, depth: u16) !void {
        // A guard against a symlink loop, and against a project deep enough
        // that the panel would be unusable anyway.
        if (depth > 8) return;

        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            for (skipped) |name| {
                if (std.mem.eql(u8, entry.name, name)) break;
            } else {
                const a = self.arena.allocator();
                const child = if (std.mem.eql(u8, path, "."))
                    try a.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(a, "{s}/{s}", .{ path, entry.name });

                const is_dir = entry.kind == .directory;
                try self.entries.append(self.gpa, .{
                    .path = child,
                    .name = child[if (std.mem.lastIndexOfScalar(u8, child, '/')) |i| i + 1 else 0..],
                    .depth = depth,
                    .directory = is_dir,
                });
                if (is_dir) try self.walk(child, depth + 1);
            }
        }
    }
};

/// What kind of file this is, for the label beside it.
fn fileKind(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".tscn")) return "scene";
    if (std.mem.eql(u8, ext, ".rg")) return "script";
    if (std.mem.eql(u8, ext, ".zig")) return "zig";
    if (strata.assets.kindForPath(path)) |kind| return @tagName(kind);
    if (std.mem.eql(u8, ext, ".import")) return "meta";
    return "";
}

fn filesPanel(ed: *Editor) Allocator.Error!void {
    if (!ed.files.scanned) ed.files.refresh();

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .x = 4, .w = 4, .y = 4, .h = 2 },
        });
        defer header.deinit();

        dvui.label(@src(), "{d} files", .{ed.files.entries.items.len}, .{
            .font = captionFont(),
            .color_text = theme.muted,
            .gravity_y = 0.5,
        });
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });

        if (dvui.button(@src(), "Refresh", .{}, .{ .padding = .all(3), .font = captionFont() })) {
            ed.files.refresh();
        }
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    for (ed.files.entries.items, 0..) |entry, i| {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = i,
            .expand = .horizontal,
        });
        defer row.deinit();

        _ = dvui.spacer(@src(), .{
            .id_extra = i,
            .min_size_content = .{ .w = @floatFromInt(6 + entry.depth * indent_per_level) },
        });

        if (entry.directory) {
            // Not clickable: there is nothing to do with a directory yet, and
            // a button that does nothing is worse than a label.
            dvui.label(@src(), "{s}/", .{entry.name}, .{
                .id_extra = i,
                .expand = .horizontal,
                .color_text = theme.muted,
                .font = dvui.themeGet().font_heading,
            });
            continue;
        }

        const kind = fileKind(entry.path);
        const openable = std.mem.eql(u8, kind, "scene") or std.mem.eql(u8, kind, "script");

        if (openable) {
            if (dvui.button(@src(), entry.name, .{}, .{
                .id_extra = i,
                .expand = .horizontal,
                .padding = .{ .x = 4, .w = 4, .y = 2, .h = 2 },
                .background = false,
                .gravity_x = 0,
            })) {
                try openFile(ed, entry.path, kind);
            }
        } else {
            dvui.label(@src(), "{s}", .{entry.name}, .{
                .id_extra = i,
                .expand = .horizontal,
                .color_text = theme.muted,
            });
        }

        if (kind.len > 0) {
            dvui.label(@src(), "{s}", .{kind}, .{
                .id_extra = i,
                .font = captionFont(),
                .color_text = theme.muted,
                .gravity_x = 1.0,
                .gravity_y = 0.5,
            });
        }
    }
}

/// Acts on a file the user picked.
fn openFile(ed: *Editor, path: []const u8, kind: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, kind, "script")) {
        // Shown directly rather than through a node's Script component, so a
        // script can be read without hunting for something that uses it.
        ed.open_script = try ed.keep(path);
        ed.mode = .script;
        return;
    }
    openScene(ed, path) catch |err| switch (err) {
        error.UnsavedChanges => ed.log(
            "{s} has unsaved changes \u{2014} save first, then open {s}",
            .{ ed.scene_path orelse "this scene", path },
        ),
        // A load failure has already logged where and why.
        error.InvalidScene => {},
        else => ed.log("open {s}: {s}", .{ path, @errorName(err) }),
    };
}

// --- mode sidebar --------------------------------------------------------

/// Fixed width, in logical pixels. Wide enough for the longest label and no
/// wider: a switcher that can be dragged to any size invites being dragged to
/// a useless one.
const sidebar_width = 56;

/// Chooses what the central panel shows.
///
/// Down the left edge rather than across the top: it is a mode, and modes read
/// as a column of alternatives. It also leaves the toolbar for actions, which
/// are a different kind of thing — the toolbar does something, the sidebar
/// changes where you are.
fn modeSidebar(ed: *Editor) Allocator.Error!void {
    var bar = dvui.box(@src(), .{ .dir = .vertical }, .{
        .min_size_content = .{ .w = sidebar_width, .h = 0 },
        .max_size_content = .{ .w = sidebar_width, .h = 100000 },
        .expand = .vertical,
        .background = true,
        .color_fill = theme.sidebar_fill,
        .padding = .{ .x = 4, .w = 4, .y = 6 },
    });
    defer bar.deinit();

    inline for (@typeInfo(Mode).@"enum".fields, 0..) |field, i| {
        const mode: Mode = @enumFromInt(field.value);
        const current = ed.mode == mode;

        // The current mode is filled rather than merely outlined, because a
        // sidebar is glanced at rather than read.
        if (dvui.button(@src(), mode.label(), .{}, .{
            .id_extra = i,
            .expand = .horizontal,
            .margin = .{ .h = 4 },
            .padding = .{ .x = 2, .w = 2, .y = 6, .h = 6 },
            .corners = .all(5),
            .font = captionFont(),
            .color_fill = if (current) theme.accent else null,
            .color_text = if (current) theme.on_accent else theme.muted,
        })) {
            ed.mode = mode;
        }
    }
}

// --- toolbar -------------------------------------------------------------

/// The menu bar.
///
/// Menus rather than a row of buttons. The row worked while there were four
/// actions and stopped when there were a dozen: a flat row makes everything
/// equally prominent, which means nothing is, and it has nowhere to put an
/// action that is used once a week.
///
/// Grouped by what the action is about, not by what it does to. Project is the
/// whole thing on disk, Scene is the one open, Editor is the tool itself, and
/// Debug is what you reach for when something is wrong.
fn toolbar(ed: *Editor) Allocator.Error!void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .padding = .{ .x = 4, .w = 4, .y = 2, .h = 2 },
    });
    defer bar.deinit();

    {
        // One menu widget holding every top-level entry, so hovering moves
        // between open menus the way a menu bar is expected to.
        var menu = dvui.menu(@src(), .horizontal, .{});
        defer menu.deinit();

        try projectMenu(ed);
        try sceneMenu(ed);
        try editorMenu(ed);
        try debugMenu(ed);
    }

    _ = dvui.spacer(@src(), .{ .expand = .horizontal });

    // Undo and redo stay as buttons. They are the most used commands in the
    // editor and their labels carry the history — burying "Undo Set Property"
    // one click deep would cost more than the space it saves.
    const undo_label = if (ed.doc.undoLabel()) |l|
        try std.fmt.allocPrint(ed.scratch.allocator(), "Undo {s}", .{l})
    else
        "Undo";
    if (actionButton(@src(), undo_label, ed.doc.canUndo(), 1)) {
        ed.doc.undo() catch {};
        try pruneSelection(ed);
    }

    const redo_label = if (ed.doc.redoLabel()) |l|
        try std.fmt.allocPrint(ed.scratch.allocator(), "Redo {s}", .{l})
    else
        "Redo";
    if (actionButton(@src(), redo_label, ed.doc.canRedo(), 2)) {
        ed.doc.redo() catch {};
        try pruneSelection(ed);
    }
}

/// Opens a top-level menu, or returns null when it is closed.
///
/// Every menu wants the same three lines; a helper keeps the interesting part
/// of each one visible.
fn openMenu(src: std.builtin.SourceLocation, label: []const u8) ?*dvui.FloatingMenuWidget {
    const r = dvui.menuItemLabel(src, label, .{ .submenu = true }, .{}) orelse return null;
    // A distinct id_extra, because dvui identifies a widget by source location
    // plus that — and here the item and its popup share a location, being
    // opened from one helper rather than two adjacent call sites.
    return dvui.floatingMenu(src, .{ .from = r }, .{ .id_extra = popup_key });
}

/// Separates a menu's popup from the item that opens it. Any constant does,
/// as long as no menu uses it for an item.
const popup_key: u64 = 0xf10a71;

/// An item that is unavailable right now.
///
/// dvui has no disabled menu item, so this dims it and swallows the click, the
/// same bargain the toolbar buttons make.
fn menuItem(label: []const u8, enabled: bool, key: u64) bool {
    const clicked = dvui.menuItemLabel(@src(), label, .{}, .{
        .id_extra = key,
        .expand = .horizontal,
        .color_text = if (enabled) null else theme.muted,
    }) != null;
    return clicked and enabled;
}

/// The project as a whole: what is on disk and what ships.
fn projectMenu(ed: *Editor) Allocator.Error!void {
    var fw = openMenu(@src(), "Project") orelse return;
    defer fw.deinit();

    if (menuItem("Save Scene", true, 0)) {
        fw.close();
        saveScene(ed);
    }
    if (menuItem("Reload Scene", ed.scene_path != null, 1)) {
        fw.close();
        reloadScene(ed);
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 4, .h = 4 } });

    if (menuItem("Export macOS Bundle", ed.scene_path != null, 2)) {
        fw.close();
        exportBundle(ed);
    }

    _ = dvui.separator(@src(), .{ .id_extra = 1, .expand = .horizontal, .margin = .{ .y = 4, .h = 4 } });

    if (menuItem("Quit", true, 3)) {
        fw.close();
        ed.quit = true;
    }
}

/// The scene that is open.
fn sceneMenu(ed: *Editor) Allocator.Error!void {
    var fw = openMenu(@src(), "Scene") orelse return;
    defer fw.deinit();

    if (menuItem("Add Node", true, 0)) {
        fw.close();
        try addNode(ed);
    }

    // The root has no parent to survive its deletion.
    const can_delete = ed.selected != .none and ed.selected != ed.root;
    if (menuItem("Delete Node", can_delete, 1)) {
        fw.close();
        const doomed = ed.selected;
        ed.selected = parentOf(ed, doomed);
        ed.doc.deleteNode(doomed) catch {};
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 4, .h = 4 } });

    // Also on the floating transport. Duplicated deliberately: the transport
    // is where you reach during work, the menu is where you look when you do
    // not yet know the transport exists.
    if (menuItem(if (isPlaying(ed)) "Stop" else "Play", true, 2)) {
        fw.close();
        if (isPlaying(ed)) stopScene(ed) else playScene(ed);
    }
}

/// The tool itself.
fn editorMenu(ed: *Editor) Allocator.Error!void {
    var fw = openMenu(@src(), "Editor") orelse return;
    defer fw.deinit();

    for (layout_mod.all_panels, 0..) |panel, i| {
        if (ed.layout.findPanel(panel) != null) continue;
        const label = try std.fmt.allocPrint(ed.scratch.allocator(), "Show {s}", .{panel});
        if (menuItem(label, true, i)) {
            fw.close();
            // Queued: the dockspace treats its layout as immutable while open,
            // and the toolbar runs before it.
            ed.pending_show = panel;
        }
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 4, .h = 4 } });

    if (menuItem("Reset Layout", true, 100)) {
        fw.close();
        ed.pending_reset = true;
    }
}

/// What you reach for when something is wrong.
fn debugMenu(ed: *Editor) Allocator.Error!void {
    var fw = openMenu(@src(), "Debug") orelse return;
    defer fw.deinit();

    if (menuItem("Log Scene Tree", ed.root != .none, 0)) {
        fw.close();
        logTree(ed, ed.root, 0);
    }
    if (menuItem("Log Assets", true, 1)) {
        fw.close();
        logAssets(ed);
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 4, .h = 4 } });

    if (menuItem("Clear Output", true, 2)) {
        fw.close();
        ed.messages.clearRetainingCapacity();
        _ = ed.log_arena.reset(.retain_capacity);
    }
}

/// Re-reads the open scene from disk, discarding nothing: the unsaved guard
/// in `openScene` applies, so this cannot lose work.
fn reloadScene(ed: *Editor) void {
    const path = ed.scene_path orelse return;
    // Copied first: `openScene` frees the arena the current path lives in.
    const owned = ed.keep(path) catch return;
    openScene(ed, owned) catch |err| switch (err) {
        error.UnsavedChanges => ed.log("reload: save first, or your edits would be lost", .{}),
        error.InvalidScene => {},
        else => ed.log("reload: {s}", .{@errorName(err)}),
    };
}

/// Exports the open scene as a .app beside the project.
fn exportBundle(ed: *Editor) void {
    const path = ed.scene_path orelse return;
    saveScene(ed);

    const stem = std.fs.path.stem(path);
    const out = std.fmt.allocPrint(ed.scratch.allocator(), "dist/{s}.app", .{stem}) catch return;

    const report = exporter.run(ed.gpa, ed.io, .{
        .scenes = &.{path},
        .output_path = out,
        .format = .macos_bundle,
    }) catch |err| {
        ed.log("export failed: {s}", .{@errorName(err)});
        return;
    };
    ed.log("exported {s}: {d} entries, {d} bytes{s}", .{
        out,
        report.entries,
        report.bytes_written,
        if (report.signed) ", signed" else "",
    });
}

/// Prints the tree to the output panel, indented.
fn logTree(ed: *Editor, id: NodeId, depth: u32) void {
    const e = ed.doc.entityOf(id) orelse return;
    const name = ed.world.get(Name, e) orelse return;

    var indent: [64]u8 = undefined;
    const width = @min(depth * 2, indent.len);
    @memset(indent[0..width], ' ');
    ed.log("{s}{s}  [{s}]", .{ indent[0..width], name.text, name.type_name });

    var child = (ed.world.get(Node, e) orelse return).first_child;
    while (child != .none) {
        logTree(ed, ed.doc.idOf(child), depth + 1);
        child = (ed.world.get(Node, child) orelse return).next_sibling;
    }
}

/// Lists imported assets with their ids, which are otherwise invisible: a
/// scene refers to them by id and nothing else shows the mapping.
fn logAssets(ed: *Editor) void {
    if (ed.library.count() == 0) {
        ed.log("no assets imported", .{});
        return;
    }
    for (ed.library.assets.items) |asset| {
        ed.log("{f}  {s}  ({s})", .{ asset.id, asset.path, @tagName(asset.kind) });
    }
}

pub const OpenError = error{
    /// The open scene has edits the file does not have. Refusing beats
    /// discarding them: there is no confirmation dialog yet, and losing work
    /// to a single click is the worst thing an editor can do.
    UnsavedChanges,
} || Allocator.Error || strata.scene.loader.FileError;

/// Replaces whatever is open with the scene at `path`.
///
/// Everything derived from the old scene goes first, in the order that keeps
/// references valid: the document forgets its nodes, the hierarchy and world
/// are rebuilt empty, and only then is the old scene's arena released — it
/// owns the strings the destroyed entities were borrowing.
pub fn openScene(ed: *Editor, path: []const u8) OpenError!void {
    if (ed.doc.isDirty()) return error.UnsavedChanges;

    // The document's registry and scene sources are configuration, not scene
    // state, so they survive the rebuild.
    const reg = ed.doc.reg;
    const sources = ed.doc.sources;
    ed.doc.deinit();
    ed.doc.* = .init(ed.gpa, ed.world, ed.tree, reg);
    ed.doc.sources = sources;

    ed.tree.deinit(ed.gpa);
    ed.tree.* = .empty;
    ed.world.deinit();
    ed.world.* = .init(ed.gpa);

    if (ed.scene) |*scene| {
        scene.deinit(ed.gpa);
        ed.scene = null;
    }

    // Every piece of editor state that named a node in the old scene. A
    // NodeId that outlives its scene resolves to nothing at best and to an
    // unrelated node at worst.
    ed.expanded.clearRetainingCapacity();
    ed.rows.clearRetainingCapacity();
    ed.root = .none;
    ed.selected = .none;
    ed.dragging = .none;
    ed.drop = null;
    ed.drop_at = null;
    ed.moving = null;
    ed.open_script = null;
    ed.mode_seeded = false;

    var diag: strata.scene.format.Diagnostic = .{};
    ed.scene = strata.scene.loader.loadFile(
        ed.gpa,
        ed.io,
        ed.world,
        ed.tree,
        reg,
        .cwd(),
        path,
        &diag,
    ) catch |err| {
        ed.log("{s}:{d}:{d}: {s}", .{ path, diag.line, diag.column, diag.message() });
        return err;
    };

    ed.root = try ed.doc.adopt(ed.scene.?.root);
    // Copied, because a path from the Files panel lives in a scan arena that
    // the next Refresh throws away.
    ed.scene_path = try ed.keep(path);
    try expandFrom(ed, ed.root);
    ed.doc.markSaved();
    ed.log("opened {s}", .{path});
}

/// Opens every row under `id`, so a freshly loaded scene arrives readable.
pub fn expandFrom(ed: *Editor, id: NodeId) Allocator.Error!void {
    try ed.expand(id);
    const e = ed.doc.entityOf(id) orelse return;
    var child = (ed.world.get(Node, e) orelse return).first_child;
    while (child != .none) {
        try expandFrom(ed, ed.doc.idOf(child));
        child = (ed.world.get(Node, child) orelse return).next_sibling;
    }
}

/// Saves and launches the runtime on the current scene.
///
/// A separate process rather than simulating in the editor. The editor
/// deliberately does not step physics or scripts — a scene that ran while you
/// edited it would drift from the file on disk — so "play" has to mean
/// something else entirely, and the runtime is already that something.
///
/// Saving first because the runtime reads the file, not the editor's memory.
/// Playing a scene and seeing the version from before your last three edits
/// would be worse than not having the button.
pub fn playScene(ed: *Editor) void {
    if (ed.root == .none) {
        ed.log("play: nothing to run", .{});
        return;
    }
    saveScene(ed);
    const path = ed.scene_path orelse {
        ed.log("play: the scene has no path to run", .{});
        return;
    };

    const runtime = runtimePath(ed) orelse {
        ed.log("play: cannot find strata_runtime beside the editor", .{});
        return;
    };

    // Spawned, not run: `run` waits for the child, which would freeze the
    // editor for as long as the game was open. Streams are inherited so the
    // runtime's own diagnostics land in the terminal the editor was started
    // from rather than vanishing.
    const child = std.process.spawn(ed.io, .{
        .argv = &.{ runtime, path },
    }) catch |err| {
        ed.log("play: {s}", .{@errorName(err)});
        return;
    };

    ed.running = child;
    ed.log("playing {s}", .{path});
}

/// Ends the playtest.
///
/// `kill` is the whole job: it signals the child, blocks until it dies, and
/// cleans up. Following it with `wait` — which is what this did first — trips
/// an assert, because `kill` has already nulled the id it asserts on.
pub fn stopScene(ed: *Editor) void {
    var child = ed.running orelse return;
    ed.running = null;

    child.kill(ed.io);
    ed.log("stopped", .{});
}

/// Notices a playtest that ended on its own, so the transport goes back to
/// Play without anyone clicking Stop.
///
/// This asked `kill(pid, 0)` first, which was wrong in exactly the case it
/// existed for: a child that has exited but not been reaped is a zombie, the
/// pid still resolves, and the signal-zero probe reports it alive forever.
/// `waitpid` with WNOHANG is the question actually being asked — has this
/// child terminated — and answers it without blocking.
///
/// Reaping here rather than through `Child.wait` means the `Child` must be
/// dropped immediately: its pid is now free for the OS to reuse, and killing
/// it later could signal an unrelated process.
fn pollPlaytest(ed: *Editor) void {
    if (@import("builtin").os.tag == .windows) return;

    const child = ed.running orelse return;
    const id = child.id orelse {
        ed.running = null;
        return;
    };

    var status: c_int = 0;
    // Zero means still running; the pid means it terminated and has now been
    // collected. Anything else is an error this has no answer for, and
    // leaving the transport alone is the safe response.
    if (std.c.waitpid(id, &status, std.c.W.NOHANG) == id) {
        ed.running = null;
        ed.log("playtest ended", .{});
    }
}

/// Whether a playtest is running right now.
pub fn isPlaying(ed: *const Editor) bool {
    return ed.running != null;
}

/// The runtime binary, looked for beside the editor.
///
/// Beside rather than on PATH: the two are built together and a mismatched
/// pair is worse than none, so the one next to this executable is the one that
/// matches it.
fn runtimePath(ed: *Editor) ?[]const u8 {
    const raw = strata.platform.c.SDL_GetBasePath() orelse return null;
    const base = std.mem.span(raw);
    return std.fs.path.join(ed.scratch.allocator(), &.{ base, "strata_runtime" }) catch null;
}

/// A button that reports its own unavailability.
///
/// dvui has no disabled state, so this dims the label and swallows the click.
/// A button that looks live and does nothing is worse than one that looks
/// dead: the first teaches you the editor is broken, the second teaches you
/// why nothing happened.
///
/// `key` disambiguates buttons sharing a source location.
fn actionButton(
    src: std.builtin.SourceLocation,
    label: []const u8,
    enabled: bool,
    key: u64,
) bool {
    const clicked = dvui.button(src, label, .{}, .{
        .id_extra = key,
        .color_text = if (enabled) null else theme.muted,
    });
    return clicked and enabled;
}

/// Where Save writes when the scene has never been named.
pub const default_scene_path = "untitled.tscn";

pub fn saveScene(ed: *Editor) void {
    if (ed.root == .none) {
        ed.log("save: nothing to save", .{});
        return;
    }
    const root = ed.doc.entityOf(ed.root) orelse {
        ed.log("save: the scene root has gone missing", .{});
        return;
    };
    const path = ed.scene_path orelse default_scene_path;

    strata.scene.loader.saveFileWithOptions(
        ed.gpa,
        ed.io,
        ed.world,
        ed.doc.reg,
        root,
        .cwd(),
        path,
        .{ .sources = ed.scene_sources.sources(), .gpa = ed.gpa },
    ) catch |err| {
        ed.log("save failed: {s}: {s}", .{ path, @errorName(err) });
        return;
    };

    ed.scene_path = path;
    ed.doc.markSaved();
    ed.log("saved {s}", .{path});
}

/// Re-adds panels the user has closed, and resets the arrangement.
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

// --- floating toolbar ----------------------------------------------------

/// The transport controls, floating over the top of the viewport.
///
/// Over the scene rather than in the main toolbar because it is about the
/// scene, not about the file: it belongs next to what it acts on. Top-centre
/// is where other editors put it, and matching that is worth more than any
/// argument for somewhere else.
///
/// An overlay rather than a floating window — a window would be draggable,
/// dismissable and separately focusable, none of which a transport wants, and
/// it would sit above the panel it belongs to rather than inside it.
fn floatingToolbar(ed: *Editor) Allocator.Error!void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 0.5,
        .margin = .{ .y = 8 },
        .padding = .all(4),
        .background = true,
        .corners = .round(10),
        .border = .all(1),
        .color_fill = theme.overlay_fill,
        .color_border = theme.overlay_border,
    });
    defer bar.deinit();

    // The viewport handles mouse input before this widget exists, so it would
    // otherwise capture every press aimed at the transport. Recording the rect
    // is what lets it decline.
    ed.transport_rect = bar.data().borderRectScale().r;

    const playing = isPlaying(ed);

    // One button that swaps rather than two side by side: the states are
    // mutually exclusive, and a row where half the controls are always dead is
    // what a toggle exists to avoid.
    if (dvui.buttonIcon(
        @src(),
        if (playing) "stop" else "play",
        if (playing) dvui.entypo.controller_stop else dvui.entypo.controller_play,
        .{},
        .{},
        .{
            .min_size_content = .{ .w = 18, .h = 18 },
            .padding = .all(6),
            .corners = .all(6),
            // Green reads as "this starts something" and red as "this ends
            // it" without being labelled, which is the point of an icon.
            .color_text = if (playing) theme.danger else theme.go,
        },
    )) {
        if (playing) stopScene(ed) else playScene(ed);
    }
}

// --- tree ----------------------------------------------------------------

fn treePanel(ed: *Editor) Allocator.Error!void {
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    if (ed.root == .none) {
        dvui.label(@src(), "(empty — use Add Node)", .{}, .{});
        return;
    }

    ed.rows.clearRetainingCapacity();
    ed.drop_at = null;
    try treeRow(ed, ed.root, 0);

    try resolveDrop(ed);
}

/// Turns the collected row rects into a drop target, and applies one if the
/// pointer was released this frame.
fn resolveDrop(ed: *Editor) Allocator.Error!void {
    if (ed.dragging == .none) {
        ed.drop = null;
        return;
    }

    ed.drop = hitTest(ed, dvui.currentWindow().mouse_pt);
    const released = ed.drop_at orelse return;
    const target = hitTest(ed, released);
    const dragged = ed.dragging;

    ed.dragging = .none;
    ed.drop = null;
    ed.drop_at = null;

    const t = target orelse return;
    applyDrop(ed, dragged, t) catch {};
}

fn hitTest(ed: *Editor, point: dvui.Point.Physical) ?DropTarget {
    for (ed.rows.items) |row| {
        if (!row.rect.contains(point)) continue;
        if (row.node == ed.dragging) return null;

        // Top and bottom quarters reorder; the middle half reparents. A node
        // with no children gets no "into" band from its own row — dropping onto
        // it still parents, which is the common intent.
        const edge = row.rect.h * 0.25;
        const offset = point.y - row.rect.y;
        const zone: DropZone = if (offset < edge)
            .before
        else if (offset > row.rect.h - edge)
            .after
        else
            .into;

        return .{ .node = row.node, .zone = zone };
    }
    return null;
}

fn applyDrop(ed: *Editor, dragged: NodeId, target: DropTarget) !void {
    switch (target.zone) {
        .into => {
            try ed.doc.reparent(dragged, target.node, .none);
            try ed.expand(target.node);
        },
        .before, .after => {
            const e = ed.doc.entityOf(target.node) orelse return;
            const node = ed.world.get(Node, e) orelse return;
            const parent = ed.doc.idOf(node.parent);

            // Dropping beside a root would make a second root, which a scene
            // cannot have.
            if (parent == .none) return;

            const before = switch (target.zone) {
                .before => target.node,
                .after => ed.doc.idOf(node.next_sibling),
                .into => unreachable,
            };
            try ed.doc.reparent(dragged, parent, before);
        },
    }
    ed.selected = dragged;
}

fn treeRow(ed: *Editor, id: NodeId, depth: u32) Allocator.Error!void {
    const e = ed.doc.entityOf(id) orelse return;
    const node = ed.world.get(Node, e) orelse return;
    const name = ed.world.get(Name, e) orelse return;

    const has_children = node.first_child != .none;
    const open = ed.isExpanded(id);
    const selected = id == ed.selected;
    const drop_here: ?DropZone = if (ed.drop) |d| (if (d.node == id) d.zone else null) else null;

    {
        // A ButtonWidget rather than a plain box: it already knows how to match
        // mouse events and hover, which is what press-to-select and
        // press-to-drag both need.
        var row: dvui.ButtonWidget = undefined;
        row.init(@src(), .{}, .{
            .id_extra = @intFromEnum(id),
            .expand = .horizontal,
            .background = selected or drop_here == .into,
            .color_fill = if (selected or drop_here == .into)
                dvui.themeGet().highlight.fill
            else
                null,
            // Without this the root's expander is clipped by the panel edge.
            .padding = .{ .x = 4, .w = 4 },
        });

        const row_rect = row.data().borderRectScale().r;
        try ed.rows.append(ed.gpa, .{ .node = id, .rect = row_rect });

        row.drawBackground();

        // ButtonWidget places children by gravity, not in a line, so the row's
        // contents need their own horizontal box.
        var content = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = @intFromEnum(id),
            .expand = .horizontal,
        });

        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = @floatFromInt(depth * indent_per_level) } });

        if (has_children) {
            // A vector icon rather than a text triangle: the embedded font has
            // no U+25B8, so a character here renders as a .notdef box. An
            // expander that says nothing is worse than the letter it replaced.
            if (dvui.buttonIcon(
                @src(),
                if (open) "collapse" else "expand",
                if (open) dvui.entypo.triangle_down else dvui.entypo.triangle_right,
                .{},
                .{},
                .{
                    .id_extra = @intFromEnum(id),
                    .padding = .all(2),
                    .margin = .{ .w = 2 },
                    .min_size_content = .{ .w = 10, .h = 10 },
                    .gravity_y = 0.5,
                },
            )) {
                ed.toggle(id);
            }
        } else {
            // Leaves reserve the same width, so names line up in a column
            // instead of stepping in and out with the branching.
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 22 } });
        }

        dvui.label(@src(), "{s}", .{name.text}, .{
            .id_extra = @intFromEnum(id),
            .expand = .horizontal,
            .gravity_y = 0.5,
        });

        // Dimmed, because the type is context and the name is the thing being
        // looked for. At equal weight the two compete and the tree reads as a
        // wall of words. Selection keeps full contrast, or the highlighted row
        // would be the one hardest to read.
        dvui.label(@src(), "{s}", .{name.type_name}, .{
            .id_extra = @intFromEnum(id),
            .font = captionFont(),
            .color_text = if (selected) null else theme.muted,
            .gravity_x = 1.0,
            .gravity_y = 0.5,
        });

        content.deinit();

        // After the children, so the expander gets first refusal on its own
        // press. dvui skips events another widget already handled, and the row
        // covers the expander's rect.
        handleRowEvents(ed, &row, id);
        row.deinit();

        // Insertion line, drawn over the row it belongs to.
        if (drop_here) |zone| {
            if (zone != .into) drawInsertLine(row_rect, zone, depth);
        }
    }

    if (!open) return;
    var child = node.first_child;
    while (child != .none) {
        try treeRow(ed, ed.doc.idOf(child), depth + 1);
        child = (ed.world.get(Node, child) orelse return).next_sibling;
    }
}

fn drawInsertLine(row_rect: dvui.Rect.Physical, zone: DropZone, depth: u32) void {
    const thickness = 2 * dvui.windowNaturalScale();
    const inset = @as(f32, @floatFromInt(depth * indent_per_level)) * dvui.windowNaturalScale();
    const line: dvui.Rect.Physical = .{
        .x = row_rect.x + inset,
        .y = if (zone == .before) row_rect.y else row_rect.y + row_rect.h - thickness,
        .w = row_rect.w - inset,
        .h = thickness,
    };
    line.fill(.{}, .{ .color = dvui.themeGet().highlight.fill orelse dvui.themeGet().text });
}

/// Press selects and arms a drag; motion promotes it to a real drag; release
/// records where the drop landed. `dragPreStart` is what lets one press mean
/// either a click or a drag without deciding up front.
fn handleRowEvents(ed: *Editor, row: *dvui.ButtonWidget, id: NodeId) void {
    for (dvui.events()) |*event| {
        if (!row.matchEvent(event)) continue;

        const me = switch (event.evt) {
            .mouse => |m| m,
            else => continue,
        };

        switch (me.action) {
            // Only press and release carry a pointer button; motion does not,
            // so the button check belongs inside these arms rather than above
            // the switch.
            .press => {
                if (!me.button.pointer()) continue;
                event.handle(@src(), row.data());
                dvui.captureMouse(row.data(), event.num);
                dvui.dragPreStart(me.button, me.p, .{ .name = drag_name, .cursor = .hand });
                ed.selected = id;
            },
            .motion => {
                if (!dvui.captured(row.data().id)) continue;
                if (dvui.dragging(me.p, drag_name) != null) {
                    event.handle(@src(), row.data());
                    ed.dragging = id;
                }
            },
            .release => {
                if (!me.button.pointer()) continue;
                if (!dvui.captured(row.data().id)) continue;
                event.handle(@src(), row.data());
                dvui.captureMouse(null, event.num);
                if (ed.dragging != .none) ed.drop_at = me.p;
                dvui.dragEnd();
            },
            else => {},
        }
    }
}

// --- inspector -----------------------------------------------------------

fn inspectorPanel(ed: *Editor) Allocator.Error!void {
    const id = ed.selected;
    const e = ed.doc.entityOf(id) orelse {
        dvui.label(@src(), "(nothing selected)", .{}, .{});
        return;
    };

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both});
    defer scroll.deinit();

    try nameSection(ed, id, e);

    for (ed.doc.reg.components) |*info| {
        if (!info.has(ed.world, e)) continue;
        try componentSection(ed, id, e, info);
    }

    try addComponentSection(ed, id, e);
}

// --- viewport ------------------------------------------------------------

/// Draws the scene. The engine builds a draw list of screen-space quads and
/// this submits them through dvui, which is what lets the viewport composite
/// with the rest of the UI. A native SDL_GPU path for the runtime consumes the
/// same list.
fn viewportPanel(ed: *Editor) Allocator.Error!void {
    var area = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .background = true,
        .color_fill = .{ .r = 0x1e, .g = 0x1e, .b = 0x22 },
    });
    defer area.deinit();

    const rect = area.data().borderRectScale().r;
    const scale = dvui.windowNaturalScale();
    const viewport: Vec2 = .{ .x = rect.w / scale, .y = rect.h / scale };
    if (viewport.x <= 0 or viewport.y <= 0) return;

    if (ed.mode == .script) {
        try scriptView(ed);
        return;
    }
    if (ed.mode == .three_d) {
        try viewport3D(ed, area.data(), rect, viewport, scale);
        return;
    }

    handleViewportInput(ed, area.data(), rect, viewport, scale);

    drawGrid(ed, rect, viewport, scale);

    const sizes: render.TextureSizes = .{ .ctx = ed, .lookup = textureSize };
    try ed.draw_list.buildAll(ed.gpa, ed.world, ed.camera, viewport, sizes, ed.fonts.provider());

    // The UI layer, laid out against the viewport panel and drawn over the
    // scene. It takes no camera, so panning and zooming leave it alone —
    // which is what a HUD does in the running game too.
    try ed.ui_layout.build(ed.gpa, ed.tree, ed.world, viewport);
    try ed.draw_list.buildUI(ed.gpa, ed.world, &ed.ui_layout, viewport, sizes, ed.fonts.provider());

    for (ed.draw_list.quads.items) |quad| {
        const color: dvui.Color = .{
            .r = channel(quad.color.r),
            .g = channel(quad.color.g),
            .b = channel(quad.color.b),
            .a = channel(quad.color.a),
        };
        if (quad.texture != .none) {
            // A glyph atlas first: it is generated rather than imported, so it
            // is not in the asset library and `image` would never find it.
            if (ed.fonts.image(quad.texture)) |img| {
                texturedQuad(quad.corners, rect, scale, color, img, quad.uv);
                continue;
            }
            if (ed.image(quad.texture)) |img| {
                texturedQuad(quad.corners, rect, scale, color, img, quad.uv);
                continue;
            }
        }
        fillQuad(quad.corners, rect, scale, color);
    }

    outlineSelection(ed, rect, viewport, scale);
    drawGizmo(ed, rect, viewport, scale);

    // The scene is drawn with raw paths and takes part in no layout, so these
    // widgets sit in the panel's own box and simply draw on top of it. An
    // overlay would be the tidier shape, but it sizes itself from its children
    // rather than from the panel, and a transport that drifts off-centre as
    // the stats text changes width is worse than a spacer.
    try floatingToolbar(ed);
    _ = dvui.spacer(@src(), .{ .expand = .vertical });

    dvui.label(@src(), "{d} drawn, {d} culled   zoom {d:.2}", .{
        ed.draw_list.quads.items.len,
        ed.draw_list.culled,
        ed.camera.zoom,
    }, .{ .font = captionFont(), .color_text = theme.muted });
}

/// Sizes for `DrawList.buildWith`. A sprite with no explicit size draws at the
/// texture's own dimensions, so this has to load the image before layout — the
/// same load the draw below would do anyway.
fn textureSize(ctx: ?*anyopaque, id: assets.AssetId) ?Vec2 {
    const ed: *Editor = @ptrCast(@alignCast(ctx.?));
    const img = ed.image(id) orelse return null;
    return .{ .x = @floatFromInt(img.width), .y = @floatFromInt(img.height) };
}

/// Draws a quad with its texture mapped over it.
///
/// Two triangles rather than dvui's image widget, because the corners are
/// already in screen space and may be rotated — a widget rect could not
/// express that.
fn texturedQuad(
    corners: [4]Vec2,
    rect: dvui.Rect.Physical,
    scale: f32,
    color: dvui.Color,
    img: *const assets.image.Image,
    uv: render.Bounds,
) void {
    // Nearest, to match the runtime's sampler: pixel art scaled up should stay
    // crisp in the editor and in the game alike.
    const source: dvui.Texture.ImageSource = .{ .pixels = .{
        .rgba = img.pixels,
        .width = img.width,
        .height = img.height,
        .interpolation = .nearest,
    } };
    const texture = source.getTexture() catch return;

    var builder: dvui.Triangles.Builder = dvui.Triangles.Builder.init(
        dvui.currentWindow().lifo(),
        4,
        6,
    ) catch return;
    defer builder.deinit(dvui.currentWindow().lifo());

    // Corner order is top-left, top-right, bottom-right, bottom-left, which is
    // also the UV order.
    const uvs = [4][2]f32{
        .{ uv.min.x, uv.min.y },
        .{ uv.max.x, uv.min.y },
        .{ uv.max.x, uv.max.y },
        .{ uv.min.x, uv.max.y },
    };
    for (corners, uvs) |corner, corner_uv| {
        builder.appendVertex(.{
            .pos = toScreen(corner, rect, scale),
            .col = .fromColor(color),
            .uv = corner_uv,
        });
    }
    builder.appendTriangles(&.{ 0, 1, 2, 0, 2, 3 });

    dvui.renderTriangles(builder.build_unowned(), texture) catch {};
}

/// Shows the source of the selected node's script.
///
/// Read-only. A real editor wants editing, dirty state, and telling a running
/// script to reload — each its own problem — and none of them are needed to
/// answer "what does this node actually do", which is the question you have
/// while looking at a scene.
fn scriptView(ed: *Editor) Allocator.Error!void {
    if (ed.open_script) |path| return showScript(ed, path);

    const e = ed.doc.entityOf(ed.selected) orelse {
        return scriptHint(ed, "Select a node to see its script.");
    };
    const script = ed.world.get(strata.script.Script, e) orelse {
        return scriptHint(ed, "This node has no script component.");
    };
    if (script.source.len == 0) {
        return scriptHint(ed, "This node's script has no source file.");
    }

    return showScript(ed, script.source);
}

fn showScript(ed: *Editor, path: []const u8) Allocator.Error!void {
    const source = ed.scriptSource(path) orelse {
        return scriptHint(ed, try std.fmt.allocPrint(
            ed.scratch.allocator(),
            "Cannot read {s}",
            .{path},
        ));
    };

    dvui.label(@src(), "{s}", .{path}, .{
        .font = captionFont(),
        .color_text = theme.muted,
        .margin = .{ .x = 8, .y = 6, .h = 4 },
    });

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    // Monospace, because a script's indentation is its structure.
    var layout = dvui.textLayout(@src(), .{}, .{
        .expand = .both,
        .font = dvui.themeGet().font_mono,
        .background = false,
    });
    layout.addText(source, .{});
    layout.deinit();
}

fn scriptHint(ed: *Editor, message: []const u8) Allocator.Error!void {
    _ = ed;
    dvui.label(@src(), "{s}", .{message}, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .color_text = theme.muted,
    });
}

// --- 3D viewport ---------------------------------------------------------

/// Orbit with a drag on empty space, select with a click, move with a drag on
/// a node or a gizmo axis, zoom with the wheel.
///
/// The same gestures as the 2D viewport, which matters more than matching any
/// particular other editor: switching between a 2D and a 3D scene should not
/// change what the mouse means.
fn handleViewport3DInput(
    ed: *Editor,
    wd: *dvui.WidgetData,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
) void {
    for (dvui.events()) |*event| {
        if (!dvui.eventMatchSimple(event, wd)) continue;

        const me = switch (event.evt) {
            .mouse => |m| m,
            else => continue,
        };
        if (ed.transport_rect.contains(me.p) and !dvui.captured(wd.id)) continue;

        const local: Vec2 = .{
            .x = (me.p.x - rect.x) / dvui.windowNaturalScale(),
            .y = (me.p.y - rect.y) / dvui.windowNaturalScale(),
        };

        switch (me.action) {
            .press => {
                if (!me.button.pointer()) continue;
                event.handle(@src(), wd);
                dvui.captureMouse(wd, event.num);

                if (me.button != .left) {
                    dvui.dragPreStart(me.button, me.p, .{ .name = orbit_drag, .cursor = .arrow_all });
                    continue;
                }
                if (beginMove3D(ed, local, viewport)) {
                    dvui.dragPreStart(me.button, me.p, .{ .name = move_drag, .cursor = .arrow_all });
                } else {
                    dvui.dragPreStart(me.button, me.p, .{ .name = orbit_drag, .cursor = .arrow_all });
                }
            },
            .motion => {
                if (!dvui.captured(wd.id)) continue;

                if (dvui.dragging(me.p, move_drag)) |_| {
                    event.handle(@src(), wd);
                    applyMove3D(ed, local, viewport);
                    continue;
                }
                if (dvui.dragging(me.p, orbit_drag)) |delta| {
                    event.handle(@src(), wd);
                    const s = dvui.windowNaturalScale();
                    ed.orbit.yaw -= delta.x / s * 0.01;
                    ed.orbit.pitch = std.math.clamp(
                        ed.orbit.pitch + delta.y / s * 0.01,
                        Orbit.min_pitch,
                        Orbit.max_pitch,
                    );
                }
            },
            .release => {
                if (!me.button.pointer()) continue;
                if (!dvui.captured(wd.id)) continue;
                event.handle(@src(), wd);
                dvui.captureMouse(null, event.num);
                dvui.dragEnd();
                finishMove(ed);
            },
            .wheel_y => {
                event.handle(@src(), wd);
                // Multiplicative, so a step feels the same close up and far
                // away. Linear zoom crawls when distant and overshoots when near.
                ed.orbit.distance = std.math.clamp(
                    ed.orbit.distance * std.math.pow(f32, 0.9, me.action.wheel_y),
                    Orbit.min_distance,
                    Orbit.max_distance,
                );
            },
            else => {},
        }
    }
}

/// Selects what the cursor is over and arms a move. False means empty space,
/// which the caller turns into an orbit.
fn beginMove3D(ed: *Editor, point: Vec2, viewport: Vec2) bool {
    const camera = ed.orbit.camera();

    if (gizmo3DAxisAt(ed, camera, point, viewport)) |axis| {
        return arm3D(ed, ed.selected, camera, point, viewport, axis);
    }

    const ray = render3d.rayThrough(camera, point, viewport);
    const hit = render3d.pick(&ed.draw_list_3d, ray);
    if (hit == .none) {
        ed.selected = .none;
        return false;
    }

    const id = ed.doc.idOf(hit);
    ed.selected = id;
    revealAncestors(ed, id);
    return arm3D(ed, id, camera, point, viewport, .free);
}

fn arm3D(
    ed: *Editor,
    id: NodeId,
    camera: render3d.Camera3D,
    point: Vec2,
    viewport: Vec2,
    axis: Axis,
) bool {
    const e = ed.doc.entityOf(id) orelse return false;
    const transform = ed.world.get(strata.scene.Transform3D, e) orelse return false;

    ed.moving = .{
        .id = id,
        .space = .three_d,
        // The 2D pair is unused in this space; `start3d` and `grab3d` are
        // what a 3D drag reads.
        .start = .{},
        .grab = .{},
        .axis = axis,
        .start3d = transform.position,
        .grab3d = grabPoint3D(ed, camera, point, viewport, axis),
    };
    return true;
}

/// Where on the drag plane the pointer is, in world space.
///
/// A free move slides along a plane facing the camera; an axis move projects
/// onto that axis. Both are answered by intersecting the pick ray with a
/// plane through the node, which is why they share this.
fn grabPoint3D(
    ed: *Editor,
    camera: render3d.Camera3D,
    point: Vec2,
    viewport: Vec2,
    axis: Axis,
) strata.math.Vec3 {
    const e = ed.doc.entityOf(ed.selected) orelse return .{};
    const transform = ed.world.get(strata.scene.Transform3D, e) orelse return .{};
    const origin = transform.world.origin;

    const ray = render3d.rayThrough(camera, point, viewport);
    const normal = dragPlaneNormal(camera, axis);
    return intersectPlane(ray, origin, normal) orelse origin;
}

/// The plane a drag slides along.
///
/// For a free move it faces the camera, so the node tracks the cursor. For an
/// axis move it contains the axis and faces the camera as much as it can —
/// dragging along an axis you are looking straight down has no good answer,
/// and this at least degrades to "barely moves" rather than "flies away".
fn dragPlaneNormal(camera: render3d.Camera3D, axis: Axis) strata.math.Vec3 {
    const to_camera = camera.position.sub(camera.target).normalized();
    const direction: strata.math.Vec3 = switch (axis) {
        .free => return to_camera,
        .x => .init(1, 0, 0),
        .y => .init(0, 1, 0),
        .z => .init(0, 0, 1),
    };
    const side = direction.cross(to_camera);
    if (side.length() < 1e-4) return to_camera;
    return side.cross(direction).normalized();
}

fn intersectPlane(
    ray: render3d.Ray,
    point: strata.math.Vec3,
    normal: strata.math.Vec3,
) ?strata.math.Vec3 {
    const denominator = ray.direction.dot(normal);
    if (@abs(denominator) < 1e-6) return null;
    const t = point.sub(ray.origin).dot(normal) / denominator;
    if (t < 0) return null;
    return ray.at(t);
}

fn applyMove3D(ed: *Editor, point: Vec2, viewport: Vec2) void {
    const drag = &(ed.moving orelse return);
    const e = ed.doc.entityOf(drag.id) orelse return;
    const transform = ed.world.get(strata.scene.Transform3D, e) orelse return;

    const camera = ed.orbit.camera();
    const now = grabPoint3D(ed, camera, point, viewport, drag.axis);
    var delta = now.sub(drag.grab3d);

    switch (drag.axis) {
        .free => {},
        .x => delta = .init(delta.x, 0, 0),
        .y => delta = .init(0, delta.y, 0),
        .z => delta = .init(0, 0, delta.z),
    }

    // World delta into the parent's space, same as the 2D path.
    const parent = parentBasis3D(ed, e);
    const local = invertBasis(parent).mulVec(delta);
    transform.position = drag.start3d.add(local);
    drag.moved = true;
}

fn parentBasis3D(ed: *Editor, e: Entity) strata.math.Mat3 {
    const node = ed.world.get(strata.scene.Node, e) orelse return .identity;
    if (node.parent == .none) return .identity;
    const parent = ed.world.get(strata.scene.Transform3D, node.parent) orelse return .identity;
    return parent.world.basis;
}

fn invertBasis(b: strata.math.Mat3) strata.math.Mat3 {
    const det = b.c0.dot(b.c1.cross(b.c2));
    if (@abs(det) < 1e-12) return .identity;
    const inv = 1 / det;
    const r0 = b.c1.cross(b.c2).scaled(inv);
    const r1 = b.c2.cross(b.c0).scaled(inv);
    const r2 = b.c0.cross(b.c1).scaled(inv);
    return .{
        .c0 = .init(r0.x, r1.x, r2.x),
        .c1 = .init(r0.y, r1.y, r2.y),
        .c2 = .init(r0.z, r1.z, r2.z),
    };
}

/// The three axis handles, in world space.
fn gizmo3DAxes(ed: *Editor, camera: render3d.Camera3D) ?struct {
    origin: strata.math.Vec3,
    length: f32,
} {
    const e = ed.doc.entityOf(ed.selected) orelse return null;
    const transform = ed.world.get(strata.scene.Transform3D, e) orelse return null;
    const origin = transform.world.origin;

    // Scaled with distance so the gizmo keeps roughly the same size on screen
    // however far away the node is. A world-sized gizmo is a speck across a
    // level and swallows the screen up close.
    const distance = camera.position.sub(origin).length();
    return .{ .origin = origin, .length = @max(distance * 0.12, 0.2) };
}

fn gizmo3DAxisAt(ed: *Editor, camera: render3d.Camera3D, point: Vec2, viewport: Vec2) ?Axis {
    const axes = gizmo3DAxes(ed, camera) orelse return null;
    const vp = camera.viewProjection(viewport);
    const origin = projectToViewport(vp, axes.origin, viewport) orelse return null;

    for ([_]struct { Axis, strata.math.Vec3 }{
        .{ .x, .init(1, 0, 0) },
        .{ .y, .init(0, 1, 0) },
        .{ .z, .init(0, 0, 1) },
    }) |entry| {
        const world_end = axes.origin.add(entry[1].scaled(axes.length));
        const end = projectToViewport(vp, world_end, viewport) orelse continue;
        if (nearSegment(point, origin, end)) return entry[0];
    }
    return null;
}

fn drawGizmo3D(
    ed: *Editor,
    camera: render3d.Camera3D,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) void {
    const axes = gizmo3DAxes(ed, camera) orelse return;
    const vp = camera.viewProjection(viewport);
    const origin = projectToViewport(vp, axes.origin, viewport) orelse return;

    const active = if (ed.moving) |m| m.axis else Axis.free;
    const highlight: dvui.Color = .{ .r = 0xff, .g = 0xd0, .b = 0x60 };

    for ([_]struct { Axis, strata.math.Vec3, dvui.Color }{
        .{ .x, .init(1, 0, 0), .{ .r = 0xe0, .g = 0x50, .b = 0x50 } },
        .{ .y, .init(0, 1, 0), .{ .r = 0x50, .g = 0xd0, .b = 0x60 } },
        .{ .z, .init(0, 0, 1), .{ .r = 0x50, .g = 0x80, .b = 0xe0 } },
    }) |entry| {
        const end = projectToViewport(vp, axes.origin.add(entry[1].scaled(axes.length)), viewport) orelse continue;
        const color = if (active == entry[0]) highlight else entry[2];
        fillLine(origin, end, 3, rect, scale, color);
        fillQuad(.{
            end.add(.{ .x = -5, .y = -5 }),
            end.add(.{ .x = 5, .y = -5 }),
            end.add(.{ .x = 5, .y = 5 }),
            end.add(.{ .x = -5, .y = 5 }),
        }, rect, scale, color);
    }
}

/// A wireframe box around the selected node, drawn on top of the scene.
fn outlineSelection3D(
    ed: *Editor,
    camera: render3d.Camera3D,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) void {
    const e = ed.doc.entityOf(ed.selected) orelse return;

    var model: ?strata.math.Mat4 = null;
    for (ed.draw_list_3d.draws.items) |draw| {
        if (draw.entity == e) model = draw.model;
    }
    const m = model orelse return;

    const vp = camera.viewProjection(viewport);
    const highlight: dvui.Color = .{ .r = 0xff, .g = 0xb0, .b = 0x30 };

    // The twelve edges of the unit cube the primitive fits inside.
    for (0..8) |i| {
        for (0..3) |bit| {
            const shift: u3 = @intCast(bit);
            const one = @as(usize, 1) << shift;
            if (i & one != 0) continue;
            const a = transformPoint(m, cubeCorner(i));
            const b = transformPoint(m, cubeCorner(i | one));
            drawLine3D(vp, a, b, highlight, rect, viewport, scale);
        }
    }
}

fn cubeCorner(i: usize) strata.math.Vec3 {
    return .init(
        if (i & 1 != 0) 0.5 else -0.5,
        if (i & 2 != 0) 0.5 else -0.5,
        if (i & 4 != 0) 0.5 else -0.5,
    );
}


/// Draws the 3D scene and handles its input.
///
/// Projected and shaded on the CPU, then filled through dvui. The runtime's
/// SDL_GPU path would be better, but dvui owns the GPU device here and
/// borrowing it for a second pipeline is a lot of plumbing for a preview.
/// Triangle counts are in the hundreds for a scene of primitives, which is
/// nothing next to what the UI itself submits.
fn viewport3D(
    ed: *Editor,
    wd: *dvui.WidgetData,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) Allocator.Error!void {
    handleViewport3DInput(ed, wd, rect, viewport);

    const camera = ed.orbit.camera();
    try ed.draw_list_3d.build(ed.gpa, ed.world, camera, viewport);

    drawGround3D(camera, rect, viewport, scale);
    try buildFacets(ed, camera, viewport);

    // Painter's algorithm: back to front, per triangle. Exact for separated
    // convex shapes and wrong for interpenetrating ones, which is the trade a
    // preview without a depth buffer has to make. The runtime has real depth
    // testing; this is for aiming a mouse at something.
    std.mem.sort(Facet, ed.facets.items, {}, farthestFirst);
    for (ed.facets.items) |facet| {
        fillQuad(.{ facet.points[0], facet.points[1], facet.points[2], facet.points[2] }, rect, scale, facet.color);
    }

    outlineSelection3D(ed, camera, rect, viewport, scale);
    drawGizmo3D(ed, camera, rect, viewport, scale);

    try floatingToolbar(ed);
    _ = dvui.spacer(@src(), .{ .expand = .vertical });

    dvui.label(@src(), "{d} drawn, {d} culled   3D", .{
        ed.draw_list_3d.draws.items.len,
        ed.draw_list_3d.culled,
    }, .{ .font = captionFont(), .color_text = theme.muted });
}

/// View-space z is negative in front of the camera, so the farthest triangle
/// has the *smallest* z. Sorting the other way draws near before far and lets
/// distant geometry paint over what is in front of it.
fn farthestFirst(_: void, a: Facet, b: Facet) bool {
    return a.depth < b.depth;
}

/// Projects every mesh's triangles, culling back faces and anything behind the
/// camera.
fn buildFacets(ed: *Editor, camera: render3d.Camera3D, viewport: Vec2) Allocator.Error!void {
    ed.facets.clearRetainingCapacity();

    const view = camera.view();
    const vp = camera.viewProjection(viewport);

    for (ed.draw_list_3d.draws.items) |draw| {
        const geometry = render3d.geometryFor(draw.mesh);

        var i: usize = 0;
        while (i < geometry.indices.len) : (i += 3) {
            var world: [3]strata.math.Vec3 = undefined;
            var behind = false;
            var screen: [3]Vec2 = undefined;
            var depth: f32 = std.math.inf(f32);

            for (0..3) |k| {
                const v = geometry.vertices[geometry.indices[i + k]];
                const local: strata.math.Vec3 = .init(v.position[0], v.position[1], v.position[2]);
                world[k] = transformPoint(draw.model, local);

                const clip = vp.mulVec4(.{ .x = world[k].x, .y = world[k].y, .z = world[k].z, .w = 1 });
                // Any vertex behind the camera drops the whole triangle.
                // Clipping it properly is a rasteriser's job; skipping it
                // costs a sliver of geometry at the very edge of the view.
                if (clip.w <= 1e-4) {
                    behind = true;
                    break;
                }
                screen[k] = .{
                    .x = (clip.x / clip.w * 0.5 + 0.5) * viewport.x,
                    .y = (0.5 - clip.y / clip.w * 0.5) * viewport.y,
                };
                const view_point = view.mulVec4(.{ .x = world[k].x, .y = world[k].y, .z = world[k].z, .w = 1 });
                // The farthest vertex rather than the centroid. A ground plane
                // spans near to far in one triangle, and its centroid sorts it
                // in front of everything standing on it; its farthest corner
                // sorts it behind, which is what a floor should be.
                depth = @min(depth, view_point.z);
            }
            if (behind) continue;

            // Back-face cull in screen space: a triangle wound clockwise on
            // screen is facing away. Cheaper than a normal-versus-view test
            // and it uses the projection that was already computed.
            const ax = screen[1].x - screen[0].x;
            const ay = screen[1].y - screen[0].y;
            const bx = screen[2].x - screen[0].x;
            const by = screen[2].y - screen[0].y;
            // Screen y grows downward, which mirrors the winding: a triangle
            // that faces the camera comes out clockwise here, and a clockwise
            // triangle in this coordinate system has a negative cross product.
            if (ax * by - ay * bx >= 0) continue;

            const normal = normalOf(draw, geometry.vertices[geometry.indices[i]]);
            try ed.facets.append(ed.gpa, .{
                .points = screen,
                // View z is negative in front of the camera, so a smaller
                // number is farther away.
                .depth = depth,
                .color = shade(draw.color, normal),
            });
        }
    }
}

fn transformPoint(m: strata.math.Mat4, p: strata.math.Vec3) strata.math.Vec3 {
    const v = m.mulVec4(.{ .x = p.x, .y = p.y, .z = p.z, .w = 1 });
    return .init(v.x, v.y, v.z);
}

fn normalOf(draw: render3d.Draw, vertex: strata.render3d.mesh.Vertex) strata.math.Vec3 {
    const local: strata.math.Vec3 = .init(vertex.normal[0], vertex.normal[1], vertex.normal[2]);
    return draw.normal.mulVec(local).normalized();
}

/// The same lighting the mesh shader uses, so the editor and the game agree
/// about what a surface looks like.
fn shade(color: strata.math.Color, normal: strata.math.Vec3) dvui.Color {
    const light: strata.math.Vec3 = comptime blk: {
        const d = strata.math.Vec3.init(-0.4, -1.0, -0.55);
        const len = @sqrt(d.x * d.x + d.y * d.y + d.z * d.z);
        break :blk .init(-d.x / len, -d.y / len, -d.z / len);
    };

    const diffuse = @max(normal.dot(light), 0);
    const fill = @max(normal.y, 0) * 0.12;
    const amount = 0.28 + diffuse * 0.85 + fill;

    return .{
        .r = channel(color.r * amount),
        .g = channel(color.g * amount),
        .b = channel(color.b * amount),
        .a = channel(color.a),
    };
}

/// A horizon grid on the y=0 plane, so the ground is findable and the scale is
/// readable at a glance.
fn drawGround3D(
    camera: render3d.Camera3D,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) void {
    const vp = camera.viewProjection(viewport);
    const extent: f32 = 20;
    const faint: dvui.Color = .{ .r = 0x3a, .g = 0x3a, .b = 0x42 };
    const axis_x: dvui.Color = .{ .r = 0x7a, .g = 0x3a, .b = 0x3a };
    const axis_z: dvui.Color = .{ .r = 0x3a, .g = 0x5a, .b = 0x7a };

    var i: i32 = -@as(i32, @intFromFloat(extent));
    while (i <= @as(i32, @intFromFloat(extent))) : (i += 1) {
        const t: f32 = @floatFromInt(i);
        drawLine3D(vp, .init(t, 0, -extent), .init(t, 0, extent), if (i == 0) axis_z else faint, rect, viewport, scale);
        drawLine3D(vp, .init(-extent, 0, t), .init(extent, 0, t), if (i == 0) axis_x else faint, rect, viewport, scale);
    }
}

/// Projects a world-space segment and draws it, or drops it if either end is
/// behind the camera.
fn drawLine3D(
    vp: strata.math.Mat4,
    a: strata.math.Vec3,
    b: strata.math.Vec3,
    color: dvui.Color,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) void {
    const pa = projectToViewport(vp, a, viewport) orelse return;
    const pb = projectToViewport(vp, b, viewport) orelse return;
    fillLine(pa, pb, 1, rect, scale, color);
}

fn projectToViewport(vp: strata.math.Mat4, p: strata.math.Vec3, viewport: Vec2) ?Vec2 {
    const clip = vp.mulVec4(.{ .x = p.x, .y = p.y, .z = p.z, .w = 1 });
    if (clip.w <= 1e-4) return null;
    return .{
        .x = (clip.x / clip.w * 0.5 + 0.5) * viewport.x,
        .y = (0.5 - clip.y / clip.w * 0.5) * viewport.y,
    };
}

fn channel(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255);
}

/// Viewport space is logical pixels from the panel's top-left; dvui draws in
/// physical pixels from the window's.
fn toScreen(p: Vec2, rect: dvui.Rect.Physical, scale: f32) dvui.Point.Physical {
    return .{ .x = rect.x + p.x * scale, .y = rect.y + p.y * scale };
}

fn fillQuad(corners: [4]Vec2, rect: dvui.Rect.Physical, scale: f32, color: dvui.Color) void {
    var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
    defer path.deinit();
    for (corners) |corner| path.addPoint(toScreen(corner, rect, scale));
    path.build().fillConvex(.{ .color = color });
}

fn fillLine(a: Vec2, b: Vec2, thickness: f32, rect: dvui.Rect.Physical, scale: f32, color: dvui.Color) void {
    // A line is just a thin quad, which keeps this to one drawing primitive.
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len == 0) return;
    const nx = -dy / len * thickness * 0.5;
    const ny = dx / len * thickness * 0.5;

    fillQuad(.{
        .{ .x = a.x + nx, .y = a.y + ny },
        .{ .x = b.x + nx, .y = b.y + ny },
        .{ .x = b.x - nx, .y = b.y - ny },
        .{ .x = a.x - nx, .y = a.y - ny },
    }, rect, scale, color);
}

/// A grid at a power-of-ten spacing chosen so lines never crowd together,
/// plus the world axes so the origin is findable at any zoom.
fn drawGrid(ed: *Editor, rect: dvui.Rect.Physical, viewport: Vec2, scale: f32) void {
    var spacing: f32 = 100;
    while (spacing * ed.camera.zoom < 40) spacing *= 10;
    while (spacing * ed.camera.zoom > 400) spacing /= 10;

    const top_left = ed.camera.screenToWorld(.{}, viewport);
    const bottom_right = ed.camera.screenToWorld(viewport, viewport);

    const grid: dvui.Color = .{ .r = 0x2c, .g = 0x2c, .b = 0x33 };
    const axis: dvui.Color = .{ .r = 0x50, .g = 0x50, .b = 0x5c };

    var x = @floor(top_left.x / spacing) * spacing;
    while (x <= bottom_right.x) : (x += spacing) {
        const sx = ed.camera.worldToScreen(.{ .x = x, .y = 0 }, viewport).x;
        const is_axis = @abs(x) < spacing * 0.01;
        fillLine(
            .{ .x = sx, .y = 0 },
            .{ .x = sx, .y = viewport.y },
            if (is_axis) 2 else 1,
            rect,
            scale,
            if (is_axis) axis else grid,
        );
    }

    var y = @floor(top_left.y / spacing) * spacing;
    while (y <= bottom_right.y) : (y += spacing) {
        const sy = ed.camera.worldToScreen(.{ .x = 0, .y = y }, viewport).y;
        const is_axis = @abs(y) < spacing * 0.01;
        fillLine(
            .{ .x = 0, .y = sy },
            .{ .x = viewport.x, .y = sy },
            if (is_axis) 2 else 1,
            rect,
            scale,
            if (is_axis) axis else grid,
        );
    }
}

fn outlineSelection(ed: *Editor, rect: dvui.Rect.Physical, viewport: Vec2, scale: f32) void {
    const e = ed.doc.entityOf(ed.selected) orelse return;
    const highlight: dvui.Color = .{ .r = 0xff, .g = 0xb0, .b = 0x30 };

    // A control has no transform to project: its rectangle is already in
    // screen space. Outlined even when it draws nothing, because an empty
    // Control is exactly the one you cannot otherwise see you have selected.
    if (ed.world.get(strata.ui.Control, e)) |control| {
        const corners = control.rect.corners();
        for (0..4) |i| {
            fillLine(corners[i], corners[(i + 1) % 4], 2, rect, scale, highlight);
        }
        return;
    }

    const transform = ed.world.get(strata.scene.Transform2D, e) orelse return;
    const shape = ed.world.get(render.ColorRect, e) orelse return;

    const half = shape.size.scaled(0.5);
    const local = [4]Vec2{
        .{ .x = -half.x, .y = -half.y },
        .{ .x = half.x, .y = -half.y },
        .{ .x = half.x, .y = half.y },
        .{ .x = -half.x, .y = half.y },
    };

    var corners: [4]Vec2 = undefined;
    for (local, 0..) |corner, i| {
        corners[i] = ed.camera.worldToScreen(transform.world.xform(corner), viewport);
    }

    for (0..4) |i| {
        fillLine(corners[i], corners[(i + 1) % 4], 2, rect, scale, highlight);
    }
}

/// Click to select, drag to move, middle or right drag to pan, wheel to zoom.
///
/// Left-drag on empty space pans too. Reserving pan to the middle button
/// alone would be more consistent, but it makes the viewport feel stuck for
/// anyone on a trackpad.
fn handleViewportInput(
    ed: *Editor,
    wd: *dvui.WidgetData,
    rect: dvui.Rect.Physical,
    viewport: Vec2,
    scale: f32,
) void {
    for (dvui.events()) |*event| {
        if (!dvui.eventMatchSimple(event, wd)) continue;

        const me = switch (event.evt) {
            .mouse => |m| m,
            else => continue,
        };
        // Anything over the floating transport belongs to it, not to the
        // scene: a click on Play must not also deselect or start a pan.
        if (ed.transport_rect.contains(me.p) and !dvui.captured(wd.id)) continue;

        const local: Vec2 = .{
            .x = (me.p.x - rect.x) / scale,
            .y = (me.p.y - rect.y) / scale,
        };

        switch (me.action) {
            .press => {
                if (!me.button.pointer()) continue;
                event.handle(@src(), wd);
                dvui.captureMouse(wd, event.num);

                // Middle and right always pan, so a node can be reached even
                // when something is sitting on top of it.
                if (me.button != .left) {
                    dvui.dragPreStart(me.button, me.p, .{ .name = pan_drag, .cursor = .arrow_all });
                    continue;
                }

                if (beginMove(ed, local, viewport)) {
                    dvui.dragPreStart(me.button, me.p, .{ .name = move_drag, .cursor = .arrow_all });
                } else {
                    dvui.dragPreStart(me.button, me.p, .{ .name = pan_drag, .cursor = .arrow_all });
                }
            },
            .motion => {
                if (!dvui.captured(wd.id)) continue;

                if (dvui.dragging(me.p, move_drag)) |_| {
                    event.handle(@src(), wd);
                    // Driven by where the pointer is, not by accumulated
                    // deltas: a delta chain drifts, and drops whatever motion
                    // happened while the frame was busy.
                    applyMove(ed, local, viewport);
                    continue;
                }

                if (dvui.dragging(me.p, pan_drag)) |delta| {
                    event.handle(@src(), wd);
                    // Drag moves the world with the cursor, so the camera moves
                    // the other way.
                    ed.camera.center = ed.camera.center.sub(.{
                        .x = delta.x / scale / ed.camera.zoom,
                        .y = delta.y / scale / ed.camera.zoom,
                    });
                }
            },
            .release => {
                if (!me.button.pointer()) continue;
                if (!dvui.captured(wd.id)) continue;
                event.handle(@src(), wd);
                dvui.captureMouse(null, event.num);
                dvui.dragEnd();
                finishMove(ed);
            },
            .wheel_y => {
                event.handle(@src(), wd);
                const factor = std.math.pow(f32, 1.1, me.action.wheel_y);
                ed.camera.zoomAround(local, viewport, factor);
            },
            else => {},
        }
    }
}

/// Selects whatever is under the pointer and arms a move. Returns false when
/// there is nothing there, which is the caller's cue to pan instead.
fn beginMove(ed: *Editor, point: Vec2, viewport: Vec2) bool {
    // A gizmo handle is checked before the picture, so grabbing an axis is
    // not stolen by whatever happens to be drawn underneath it.
    if (gizmoAxisAt(ed, point, viewport)) |axis| {
        return arm(ed, ed.selected, point, viewport, axis);
    }

    const hit = ed.draw_list.pick(point);
    if (hit == .none) {
        ed.selected = .none;
        return false;
    }

    const id = ed.doc.idOf(hit);
    ed.selected = id;
    revealAncestors(ed, id);
    return arm(ed, id, point, viewport, .free);
}

fn arm(ed: *Editor, id: NodeId, point: Vec2, viewport: Vec2, axis: Axis) bool {
    const e = ed.doc.entityOf(id) orelse return false;
    const transform = ed.world.get(strata.scene.Transform2D, e) orelse return false;

    ed.moving = .{
        .id = id,
        .space = .two_d,
        .start = transform.position,
        .grab = ed.camera.screenToWorld(point, viewport),
        .axis = axis,
    };
    return true;
}

/// Writes the dragged position straight into the world.
///
/// Not through the document: that would push an undo entry per motion event.
/// The real edit happens once, on release.
fn applyMove(ed: *Editor, point: Vec2, viewport: Vec2) void {
    const drag = &(ed.moving orelse return);
    const e = ed.doc.entityOf(drag.id) orelse return;
    const transform = ed.world.get(strata.scene.Transform2D, e) orelse return;

    var delta = ed.camera.screenToWorld(point, viewport).sub(drag.grab);
    switch (drag.axis) {
        .free => {},
        .x => delta.y = 0,
        .y => delta.x = 0,
        // A 2D drag has no third axis; the 3D viewport handles its own.
        .z => return,
    }

    // The delta is in world space and position is local, so it goes through
    // the parent's inverse basis — dragging a child of a rotated or scaled
    // node otherwise moves it at the wrong angle and the wrong speed.
    transform.position = drag.start.add(parentBasis(ed, e).inverse().basisXform(delta));
    drag.moved = true;
}

/// Turns the finished drag into a single undoable edit.
fn finishMove(ed: *Editor) void {
    const drag = ed.moving orelse return;
    ed.moving = null;
    if (!drag.moved) return;

    const e = ed.doc.entityOf(drag.id) orelse return;

    // The drag knows which space it ran in. Asking the node instead would
    // pick the wrong component whenever it carries both transforms, and the
    // resulting undo entry resets a transform the user never touched.
    switch (drag.space) {
        .three_d => {
            const transform = ed.world.get(strata.scene.Transform3D, e) orelse return;
            const final = transform.position;
            // The original goes back first, so the document records the move
            // that was made rather than a no-op from the dragged value to
            // itself.
            transform.position = drag.start3d;
            ed.doc.setField(drag.id, "transform3d", "position", .tuple3(final.x, final.y, final.z)) catch {
                transform.position = final;
            };
        },
        .two_d => {
            const transform = ed.world.get(strata.scene.Transform2D, e) orelse return;
            const final = transform.position;
            transform.position = drag.start;
            ed.doc.setField(drag.id, "transform2d", "position", .tuple2(final.x, final.y)) catch {
                transform.position = final;
            };
        },
    }
}

/// The world basis a node's local position is expressed in.
fn parentBasis(ed: *Editor, e: Entity) strata.math.Affine2D {
    const node = ed.world.get(strata.scene.Node, e) orelse return .identity;
    if (node.parent == .none) return .identity;
    const parent = ed.world.get(strata.scene.Transform2D, node.parent) orelse return .identity;
    return parent.world;
}

/// Expands the tree rows above `id`, so selecting in the viewport scrolls the
/// matching row into view rather than leaving it hidden inside a collapsed
/// branch.
fn revealAncestors(ed: *Editor, id: NodeId) void {
    const e = ed.doc.entityOf(id) orelse return;
    var walk = ed.world.get(strata.scene.Node, e);
    while (walk) |node| {
        if (node.parent == .none) break;
        ed.expanded.put(ed.gpa, ed.doc.idOf(node.parent), {}) catch return;
        walk = ed.world.get(strata.scene.Node, node.parent);
    }
}

/// Which gizmo handle is under the pointer, if any.
fn gizmoAxisAt(ed: *Editor, point: Vec2, viewport: Vec2) ?Axis {
    const origin = gizmoOrigin(ed, viewport) orelse return null;

    // X first, arbitrarily but consistently: the two handles only overlap at
    // the origin, where either answer is as good.
    if (nearSegment(point, origin, origin.add(.init(gizmo_length, 0)))) return .x;
    if (nearSegment(point, origin, origin.add(.init(0, gizmo_length)))) return .y;
    return null;
}

fn gizmoOrigin(ed: *Editor, viewport: Vec2) ?Vec2 {
    const e = ed.doc.entityOf(ed.selected) orelse return null;
    const transform = ed.world.get(strata.scene.Transform2D, e) orelse return null;
    return ed.camera.worldToScreen(transform.world.origin, viewport);
}

/// Whether `point` is within grab distance of the segment `a`-`b`.
fn nearSegment(point: Vec2, a: Vec2, b: Vec2) bool {
    const ab = b.sub(a);
    const length_squared = ab.x * ab.x + ab.y * ab.y;
    if (length_squared == 0) return false;

    const ap = point.sub(a);
    const t = std.math.clamp((ap.x * ab.x + ap.y * ab.y) / length_squared, 0, 1);
    const closest = a.add(ab.scaled(t));
    const dx = point.x - closest.x;
    const dy = point.y - closest.y;
    return dx * dx + dy * dy <= gizmo_grab * gizmo_grab;
}

/// Draws the move gizmo on the selected node.
fn drawGizmo(ed: *Editor, rect: dvui.Rect.Physical, viewport: Vec2, scale: f32) void {
    const origin = gizmoOrigin(ed, viewport) orelse return;

    const x_end = origin.add(.init(gizmo_length, 0));
    const y_end = origin.add(.init(0, gizmo_length));

    // Red for x and green for y, which is the convention every other tool
    // uses; a different one here would be a small tax on everyone.
    const active = ed.moving;
    const x_color: dvui.Color = if (active != null and active.?.axis == .x)
        .{ .r = 0xff, .g = 0xd0, .b = 0x60 }
    else
        .{ .r = 0xe0, .g = 0x50, .b = 0x50 };
    const y_color: dvui.Color = if (active != null and active.?.axis == .y)
        .{ .r = 0xff, .g = 0xd0, .b = 0x60 }
    else
        .{ .r = 0x50, .g = 0xd0, .b = 0x60 };

    fillLine(origin, x_end, 3, rect, scale, x_color);
    fillLine(origin, y_end, 3, rect, scale, y_color);

    // A square cap on each, big enough to aim at.
    for ([_]struct { Vec2, dvui.Color }{ .{ x_end, x_color }, .{ y_end, y_color } }) |cap| {
        const h = 5;
        fillQuad(.{
            cap[0].add(.init(-h, -h)),
            cap[0].add(.init(h, -h)),
            cap[0].add(.init(h, h)),
            cap[0].add(.init(-h, h)),
        }, rect, scale, cap[1]);
    }
}

const pan_drag = "strata.viewport.pan";
const move_drag = "strata.viewport.move";
const orbit_drag = "strata.viewport.orbit";

fn outputPanel(ed: *Editor) Allocator.Error!void {
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    if (ed.messages.items.len == 0) {
        dvui.label(@src(), "(nothing yet)", .{}, .{});
        return;
    }
    for (ed.messages.items, 0..) |message, i| {
        dvui.label(@src(), "{s}", .{message}, .{ .id_extra = i, .expand = .horizontal });
    }
}

fn nameSection(ed: *Editor, id: NodeId, e: Entity) Allocator.Error!void {
    const name = ed.world.get(Name, e) orelse return;

    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();

    dvui.label(@src(), "Name", .{}, .{ .min_size_content = .{ .w = 90 }, .gravity_y = 0.5 });

    // `.internal` gives dvui per-widget-id storage that persists across
    // frames. A shared buffer would leak one node's name into the next, and
    // one allocated from the per-frame scratch arena would be freed underneath
    // the widget.
    var entry = dvui.textEntry(@src(), .{ .text = .{ .internal = .{ .limit = 128 } } }, .{
        .expand = .horizontal,
        .id_extra = @intFromEnum(id),
    });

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

    const folded = ed.folded.contains(componentKey(info));

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = componentKey(info),
            .expand = .horizontal,
        });
        defer header.deinit();

        // A body with physics, a sprite and two transforms runs to twenty
        // fields; without folding, the one being edited is always off screen.
        if (dvui.buttonIcon(
            @src(),
            if (folded) "expand" else "collapse",
            if (folded) dvui.entypo.triangle_right else dvui.entypo.triangle_down,
            .{},
            .{},
            .{
                .id_extra = componentKey(info),
                .padding = .all(2),
                .margin = .{ .w = 4 },
                .min_size_content = .{ .w = 10, .h = 10 },
                .gravity_y = 0.5,
            },
        )) {
            ed.toggleFold(componentKey(info));
        }

        dvui.label(@src(), "{s}", .{info.name}, .{
            .id_extra = componentKey(info),
            .font = dvui.themeGet().font_heading,
            .gravity_y = 0.5,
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

    if (folded) return;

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
        .min_size_content = .{ .w = 64 },
        .gravity_y = 0.5,
    });

    switch (kind) {
        .entity => try referenceField(ed, id, e, info, index),
        .bool => try boolField(ed, id, e, info, index),
        .asset => try assetField(ed, id, e, info, index),
        .enumeration => try choiceField(ed, id, e, info, index),
        .string => try readOnlyField(ed, e, info, index),
        .int, .uint => try intField(ed, id, e, info, index),
        .float => try scalarField(ed, id, e, info, index),
        .vec2 => try tupleField(ed, id, e, info, index, 2),
        .vec3 => try tupleField(ed, id, e, info, index, 3),
        .quat, .color => try tupleField(ed, id, e, info, index, 4),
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

    // Equal space rather than plain expand: dvui hands all the slack to the
    // first expanding child, which is invisible for a vec2 but pushes lanes
    // three and four of a colour or a quaternion off the panel entirely.
    var lanes = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{
        .id_extra = fieldKey(info, index, 0),
        .expand = .horizontal,
    });
    defer lanes.deinit();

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

/// Picks one of an enum field's variants.
fn choiceField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    const choices = info.fields[index].choices;

    var chosen: usize = 0;
    for (choices, 0..) |name, i| {
        if (std.mem.eql(u8, name, current.string)) chosen = i;
    }

    if (dvui.dropdown(@src(), choices, .{ .choice = &chosen }, .{}, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
    })) {
        ed.doc.setField(id, info.name, info.fields[index].name, .{
            .string = choices[chosen],
        }) catch {};
    }
}

/// Picks an asset from the project library.
///
/// A dropdown of paths rather than a text box of ids: the id is what gets
/// stored, but nobody can pick one out of a hex string.
fn assetField(ed: *Editor, id: NodeId, e: Entity, info: *const ComponentInfo, index: usize) Allocator.Error!void {
    const current = info.getField(ed.world, e, index) catch return;
    const current_id = current.asset;

    const scratch = ed.scratch.allocator();
    var labels: std.ArrayList([]const u8) = .empty;
    var ids: std.ArrayList(assets.AssetId) = .empty;

    // Index 0 clears the field, so a sprite can go back to untextured without
    // hand-editing the scene.
    try labels.append(scratch, "(none)");
    try ids.append(scratch, .none);

    var chosen: usize = 0;
    for (ed.library.assets.items) |asset| {
        if (asset.kind != .texture) continue;
        if (asset.id == current_id) chosen = ids.items.len;
        try labels.append(scratch, asset.path);
        try ids.append(scratch, asset.id);
    }

    // An id the library does not know about — a scene from another project, or
    // an asset that was deleted. Shown rather than silently reset to (none),
    // because dropping it would lose the reference on the next save.
    if (current_id != .none and chosen == 0) {
        chosen = ids.items.len;
        try labels.append(scratch, try std.fmt.allocPrint(scratch, "missing ({f})", .{current_id}));
        try ids.append(scratch, current_id);
    }

    if (dvui.dropdown(@src(), labels.items, .{ .choice = &chosen }, .{}, .{
        .id_extra = fieldKey(info, index, 1),
        .expand = .horizontal,
    })) {
        ed.doc.setField(id, info.name, info.fields[index].name, .{ .asset = ids.items[chosen] }) catch {};
    }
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

const testing = std.testing;

/// Exercises the drop logic without a window. The gesture itself is dvui's
/// business; which node lands where is ours, and that is where the bugs are.
const Fixture = struct {
    world: World,
    tree: Hierarchy,
    doc: Document,
    ed: Editor,
    dock: dvui.DockingWidget.Layout.DockLayout,
    gpa: Allocator,

    fn init(gpa: Allocator) !*Fixture {
        const self = try gpa.create(Fixture);
        self.* = .{
            .world = .init(gpa),
            .tree = .empty,
            .doc = undefined,
            .ed = undefined,
            .dock = try layout_mod.buildDefault(gpa),
            .gpa = gpa,
        };
        self.doc = .init(gpa, &self.world, &self.tree, strata.scene.builtin_registry);
        self.ed = .init(gpa, std.testing.io, &self.world, &self.tree, &self.doc, &self.dock);
        return self;
    }

    fn deinit(self: *Fixture) void {
        const gpa = self.gpa;
        self.ed.deinit();
        self.doc.deinit();
        self.dock.deinit();
        self.tree.deinit(gpa);
        self.world.deinit();
        gpa.destroy(self);
    }

    /// Lays rows out as 20-pixel bands stacked from y=0, matching what the
    /// tree would produce.
    fn layout(self: *Fixture, nodes: []const NodeId) !void {
        self.ed.rows.clearRetainingCapacity();
        for (nodes, 0..) |node, i| {
            try self.ed.rows.append(self.gpa, .{
                .node = node,
                .rect = .{ .x = 0, .y = @floatFromInt(i * 20), .w = 200, .h = 20 },
            });
        }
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
};

fn at(x: f32, y: f32) dvui.Point.Physical {
    return .{ .x = x, .y = y };
}

test "a row's bands split into reorder, reparent, reorder" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    f.ed.dragging = root;
    try f.layout(&.{ root, a });

    // Row A spans y 20..40, so 20..25 is before, 25..35 is into, 35..40 is after.
    try testing.expectEqual(DropZone.before, hitTest(&f.ed, at(10, 21)).?.zone);
    try testing.expectEqual(DropZone.into, hitTest(&f.ed, at(10, 30)).?.zone);
    try testing.expectEqual(DropZone.after, hitTest(&f.ed, at(10, 39)).?.zone);
    try testing.expectEqual(a, hitTest(&f.ed, at(10, 30)).?.node);
}

test "the dragged row and empty space are not drop targets" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    f.ed.dragging = a;
    try f.layout(&.{ root, a });

    // Dropping a node onto itself is meaningless, and below the last row there
    // is nothing to drop onto.
    try testing.expect(hitTest(&f.ed, at(10, 30)) == null);
    try testing.expect(hitTest(&f.ed, at(10, 500)) == null);
    try testing.expect(hitTest(&f.ed, at(10, 10)) != null);
}

test "dropping into a node reparents it there" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    const b = try f.doc.createNode(root, .none, "Node2D", "B");

    try applyDrop(&f.ed, b, .{ .node = a, .zone = .into });

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"A"}), f.childNames(root, &buf));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"B"}), f.childNames(a, &buf));
    // The target opens so the moved node is visible where it landed.
    try testing.expect(f.ed.expanded.contains(a));
    try testing.expectEqual(b, f.ed.selected);
    try Hierarchy.checkInvariants(&f.world);
}

test "dropping before and after reorders among siblings" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    _ = try f.doc.createNode(root, .none, "Node2D", "B");
    const c = try f.doc.createNode(root, .none, "Node2D", "C");

    var buf: [8][]const u8 = undefined;

    try applyDrop(&f.ed, c, .{ .node = a, .zone = .before });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "C", "A", "B" }), f.childNames(root, &buf));

    try applyDrop(&f.ed, c, .{ .node = a, .zone = .after });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "C", "B" }), f.childNames(root, &buf));
    try Hierarchy.checkInvariants(&f.world);
}

test "dropping after the last sibling appends" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    const b = try f.doc.createNode(root, .none, "Node2D", "B");

    try applyDrop(&f.ed, a, .{ .node = b, .zone = .after });

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "B", "A" }), f.childNames(root, &buf));
    try Hierarchy.checkInvariants(&f.world);
}

test "a node moves between parents, keeping its own subtree" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    const b = try f.doc.createNode(root, .none, "Node2D", "B");
    const branch = try f.doc.createNode(a, .none, "Node2D", "Branch");
    const leaf = try f.doc.createNode(branch, .none, "Node2D", "Leaf");

    try applyDrop(&f.ed, branch, .{ .node = b, .zone = .into });

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), f.childNames(a, &buf));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Branch"}), f.childNames(b, &buf));
    try testing.expectEqual(
        f.doc.entityOf(branch).?,
        f.world.get(Node, f.doc.entityOf(leaf).?).?.parent,
    );
    try testing.expectEqual(@as(u8, 3), f.world.get(Node, f.doc.entityOf(leaf).?).?.depth);
    try Hierarchy.checkInvariants(&f.world);
}

test "dropping beside the root is refused" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");

    // A scene has exactly one root, so there is nowhere for a sibling of it
    // to go.
    try applyDrop(&f.ed, a, .{ .node = root, .zone = .before });
    try applyDrop(&f.ed, a, .{ .node = root, .zone = .after });

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"A"}), f.childNames(root, &buf));
    try Hierarchy.checkInvariants(&f.world);
}

test "dropping a node into its own descendant is refused" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const parent = try f.doc.createNode(root, .none, "Node2D", "Parent");
    const child = try f.doc.createNode(parent, .none, "Node2D", "Child");

    try testing.expectError(
        error.IllegalMove,
        applyDrop(&f.ed, parent, .{ .node = child, .zone = .into }),
    );

    var buf: [8][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Parent"}), f.childNames(root, &buf));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Child"}), f.childNames(parent, &buf));
    try Hierarchy.checkInvariants(&f.world);
}

test "a drop is a single undo step" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const root = try f.doc.createNode(.none, .none, "Node2D", "Root");
    const a = try f.doc.createNode(root, .none, "Node2D", "A");
    const b = try f.doc.createNode(root, .none, "Node2D", "B");

    try applyDrop(&f.ed, b, .{ .node = a, .zone = .into });
    try testing.expectEqualStrings("Move Node", f.doc.undoLabel().?);

    var buf: [8][]const u8 = undefined;
    try f.doc.undo();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "A", "B" }), f.childNames(root, &buf));

    try f.doc.redo();
    try testing.expectEqualDeep(@as([]const []const u8, &.{"A"}), f.childNames(root, &buf));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"B"}), f.childNames(a, &buf));
    try Hierarchy.checkInvariants(&f.world);
}
