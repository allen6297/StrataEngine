//! UI nodes: rectangles laid out against the screen rather than the world.
//!
//! A `Control` carries no `Transform2D`. A UI element *is* a rectangle
//! positioned relative to its parent's rectangle, and routing that through a
//! transform would mean decomposing every layout answer back out of a matrix —
//! while leaving "what does rotating a panel mean" as a question someone
//! eventually asks. Keeping the two apart is also why UI never has to agree
//! with the camera about anything.
//!
//! Position comes from anchors and offsets. An anchor is a fraction of the
//! parent's rectangle; an offset is pixels from wherever that fraction landed:
//!
//!     anchor_min (0,0)  anchor_max (0,0)   fixed box in the top-left corner
//!     anchor_min (0,0)  anchor_max (1,1)   fills the parent; offsets are insets
//!     anchor_min (1,0)  anchor_max (1,0)   fixed box pinned to the top-right
//!     anchor_min (0,1)  anchor_max (1,1)   full-width strip along the bottom
//!
//! One rule covers pinning, stretching and margins with no mode flag, which is
//! what makes it worth more than "a position plus a corner to measure it from".
//! A resize moves an anchored control without anything running per frame.
//!
//! **Layout is its own pass, not part of `app.step`.** It needs the viewport
//! size, and `step` is deliberately free of anything screen-shaped so it can be
//! driven headlessly. Callers run it just before building the draw list, which
//! is the only thing downstream of it.
//!
//! **It also walks the tree rather than the depth buckets.** Transform
//! propagation goes level by level because order within a level is irrelevant
//! to it. For UI it is not: a panel has to be painted before the children
//! sitting on it, and siblings paint in the order the scene lists them. So the
//! pass is a pre-order walk, and it records that order as it goes.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("assets.zig");
const ecs = @import("ecs.zig");
const math = @import("math.zig");
const scene = @import("scene.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Rect = math.Rect;
const Color = math.Color;
const AssetId = assets.AssetId;
const Node = scene.Node;
const Hierarchy = scene.Hierarchy;

/// The base of every UI node: a rectangle anchored to its parent's.
///
/// A `Control` on its own draws nothing. It is the layout, and `Panel`,
/// `TextureRect` and `Label` are what fill the rectangle it works out — the
/// same split as `Transform2D` and the things that draw at one.
pub const Control = struct {
    pub const component_name = "control";
    /// Both are rewritten by `Layout.build` every frame, so serialising them
    /// would put noise in the scene file that changes with the window size.
    pub const skip_fields = .{ "rect", "visible_in_tree" };

    /// Fractions of the parent rectangle, 0..1. Equal min and max pin a corner;
    /// spreading them stretches with the parent.
    anchor_min: Vec2 = .{},
    anchor_max: Vec2 = .{},
    /// Pixels from the anchored point. With stretched anchors these read as
    /// margins, which is why `offset_max` is measured from `anchor_max` rather
    /// than being a size — a size cannot express "16px in from the right edge".
    offset_min: Vec2 = .{},
    offset_max: Vec2 = .{ .x = 120, .y = 48 },
    /// Hides this node and everything under it. Hiding a subtree from its root
    /// is the operation anyone actually wants; hiding one node and leaving its
    /// children floating is not.
    visible: bool = true,
    /// Share of a container's leftover space this control claims along the
    /// container's axis. Zero takes its natural size and no more.
    ///
    /// A weight rather than a flag, because equal weights splitting evenly and
    /// a 2 taking twice a 1 is the same field doing strictly more. Meaningless
    /// outside a container — nothing else has leftover space to hand out.
    grow: f32 = 0,

    /// Screen-space, written by `Layout.build`. Stale until it next runs.
    rect: Rect = .{},
    /// Whether every `Control` from here to the root is visible. Also written
    /// by `Layout.build`; `visible` is the authored answer, this is the
    /// effective one.
    visible_in_tree: bool = true,

    /// Where this control lands inside `parent`.
    pub fn solve(c: Control, parent: Rect) Rect {
        const near: Vec2 = .init(
            parent.position.x + c.anchor_min.x * parent.size.x + c.offset_min.x,
            parent.position.y + c.anchor_min.y * parent.size.y + c.offset_min.y,
        );
        const far: Vec2 = .init(
            parent.position.x + c.anchor_max.x * parent.size.x + c.offset_max.x,
            parent.position.y + c.anchor_max.y * parent.size.y + c.offset_max.y,
        );
        // Clamped rather than flipped: an over-inset control should collapse
        // where it is, not turn inside out and reappear across the parent.
        return .{
            .position = near,
            .size = .init(@max(far.x - near.x, 0), @max(far.y - near.y, 0)),
        };
    }

    /// The size this control asks for inside a container.
    ///
    /// A container positions its children itself, so their anchors have nothing
    /// to resolve against and are ignored; the offsets are read as a plain box
    /// instead. That reuses the two fields already there rather than adding a
    /// `min_size` that would mean nothing anywhere else — and it keeps the
    /// authored numbers in the inspector saying what the node's size is either
    /// way.
    pub fn natural(c: Control) Vec2 {
        return .init(
            @max(c.offset_max.x - c.offset_min.x, 0),
            @max(c.offset_max.y - c.offset_min.y, 0),
        );
    }
};

/// A solid fill over the control's rectangle.
///
/// `Panel` rather than reusing `ColorRect`, which is a world-space quad centred
/// on its node — it takes its size from itself and scrolls with the camera,
/// which is the opposite of both things a UI rectangle does.
pub const Panel = struct {
    pub const component_name = "panel";

    color: Color = .{ .r = 0.13, .g = 0.14, .b = 0.18, .a = 0.92 },
};

/// A control that answers the pointer.
///
/// Three colours rather than one plus a formula: "the hover colour is the
/// normal one lightened by 15%" is a rule that stops holding the moment
/// someone wants a dark button, and it is not a rule anyone can see in the
/// inspector. Three fields say what they are.
pub const Button = struct {
    pub const component_name = "button";
    /// Driven by the pointer every frame. Serialising them would record
    /// whatever the mouse happened to be doing when the scene was saved.
    pub const skip_fields = .{ "hovered", "held", "clicked" };

    normal: Color = .{ .r = 0.29, .g = 0.45, .b = 0.72, .a = 1 },
    hover: Color = .{ .r = 0.36, .g = 0.54, .b = 0.84, .a = 1 },
    pressed: Color = .{ .r = 0.21, .g = 0.33, .b = 0.55, .a = 1 },

    /// The pointer is over this button and nothing is drawn in front of it.
    hovered: bool = false,
    /// The press that is currently down started on this button. Stays true
    /// while the pointer wanders off, because coming back and releasing is
    /// still a click.
    held: bool = false,
    /// True for the single frame a press and its release both landed here.
    clicked: bool = false,

    /// What to fill the rectangle with, given the state.
    ///
    /// Pressed only while the pointer is still over it: dragging off a held
    /// button pops it back out, which is the affordance that says releasing
    /// here will not activate it.
    pub fn color(self: Button) Color {
        if (self.held and self.hovered) return self.pressed;
        if (self.hovered) return self.hover;
        return self.normal;
    }
};

/// Where the pointer is and whether its main button is down.
///
/// Held state rather than events, matching the keyboard: edges are cheap to
/// derive and an event queue would have to be drained by exactly one consumer.
pub const Pointer = struct {
    /// Same pixel space as the viewport the layout was built against.
    position: Vec2 = .{},
    down: bool = false,
};

/// Pointer state that has to survive between frames.
///
/// Owned by the caller, like `app.Clock`, because it is the frame loop that
/// knows when a frame boundary is. Two fields is the whole of it: which button
/// took the press, and what the pointer was doing last time.
pub const Interaction = struct {
    /// The button the current press started on. A release only counts as a
    /// click when it lands on the same one — press, drag away, release is a
    /// cancelled click everywhere else, and it should be here too.
    pressed: Entity = .none,
    /// Last frame's button state, for deriving the press and release edges.
    was_down: bool = false,

    pub const idle: Interaction = .{};

    /// Brings every `Button` up to date with the pointer.
    ///
    /// **Runs against the layout the previous frame left behind, and that is
    /// deliberate.** The user clicked what was on the screen, which is the
    /// previous frame's rectangles; hit-testing against rectangles they have
    /// not seen yet would miss whenever the UI moved. It also puts this before
    /// scripts in the frame, so a script asking "was this clicked" gets an
    /// answer from the same frame rather than the next one.
    pub fn update(
        self: *Interaction,
        world: *World,
        layout: *const Layout,
        pointer: Pointer,
    ) void {
        const over = layout.pick(world, pointer.position);
        const press = pointer.down and !self.was_down;
        const release = !pointer.down and self.was_down;
        self.was_down = pointer.down;

        if (press) {
            self.pressed = if (over != .none and world.has(Button, over)) over else .none;
        }

        const pool = world.pool(Button) orelse return;
        for (pool.entities(), pool.values()) |e, *button| {
            // A button with no control has no rectangle and can never be the
            // pick, so this only matters for keeping its state honest. One
            // hidden by an ancestor is not clickable either.
            const live = if (world.get(Control, e)) |c| c.visible_in_tree else false;

            button.hovered = live and e == over;
            button.held = live and pointer.down and e == self.pressed;
            // Assigned rather than set, so last frame's click clears itself
            // without a separate pass to do it.
            button.clicked = release and e == self.pressed and button.hovered;
        }

        if (release) self.pressed = .none;
    }
};

/// How a texture fills a rectangle that is not its own shape.
pub const Stretch = enum {
    /// Fill the rectangle, distorting if the aspects differ.
    stretch,
    /// Draw at the image's own pixel size from the rectangle's top-left.
    keep,
    /// Largest size that fits inside the rectangle with the aspect intact,
    /// centred in whatever is left over.
    keep_aspect,
};

/// A picture in a control's rectangle.
pub const TextureRect = struct {
    pub const component_name = "texturerect";

    texture: AssetId = .none,
    /// Multiplied with the texture. White leaves it alone.
    color: Color = .{},
    stretch: Stretch = .stretch,

    /// The rectangle to draw the texture in, given the control's rectangle and
    /// the image's own size.
    ///
    /// A `null` size means nobody could say how big the image is, which only
    /// `keep` and `keep_aspect` need; both fall back to filling the rectangle,
    /// because a control that vanishes for want of a texture size is harder to
    /// diagnose than one drawn at the wrong aspect.
    pub fn place(self: TextureRect, rect: Rect, texture_size: ?Vec2) Rect {
        const natural = texture_size orelse return rect;
        if (natural.x <= 0 or natural.y <= 0) return rect;

        return switch (self.stretch) {
            .stretch => rect,
            .keep => .{ .position = rect.position, .size = natural },
            .keep_aspect => blk: {
                const scale = @min(rect.size.x / natural.x, rect.size.y / natural.y);
                const size = natural.scaled(scale);
                break :blk .{
                    .position = rect.center().sub(size.scaled(0.5)),
                    .size = size,
                };
            },
        };
    }
};

/// Which way a box container stacks.
pub const Axis = enum {
    horizontal,
    vertical,

    /// The component along the stacking direction.
    pub fn main(a: Axis, v: Vec2) f32 {
        return switch (a) {
            .horizontal => v.x,
            .vertical => v.y,
        };
    }

    /// The component across it.
    pub fn cross(a: Axis, v: Vec2) f32 {
        return switch (a) {
            .horizontal => v.y,
            .vertical => v.x,
        };
    }

    pub fn vec(a: Axis, main_v: f32, cross_v: f32) Vec2 {
        return switch (a) {
            .horizontal => .init(main_v, cross_v),
            .vertical => .init(cross_v, main_v),
        };
    }
};

/// Where a run of children sits when it does not fill the container.
pub const BoxAlign = enum { start, centre, end };

/// What a box container does, with the axis folded in.
///
/// `VBoxContainer` and `HBoxContainer` are separate components rather than one
/// with an axis field, so the node you add is already stacking the way its
/// name says. A single component would leave `VBoxContainer` and
/// `HBoxContainer` as the same bundle, since a node type is a list of
/// components and cannot set a field's value. Both reduce to this, and the
/// layout below is written once.
pub const Box = struct {
    axis: Axis,
    separation: f32,
    padding: Vec2,
    alignment: BoxAlign,
};

/// Stacks its children top to bottom, each stretched to the full width.
pub const VBoxContainer = struct {
    pub const component_name = "vbox";

    /// Gap between children. Not applied before the first or after the last —
    /// that is what `padding` is for, and doing both would double up.
    separation: f32 = 8,
    padding: Vec2 = .{},
    alignment: BoxAlign = .start,

    pub fn box(self: VBoxContainer) Box {
        return .{
            .axis = .vertical,
            .separation = self.separation,
            .padding = self.padding,
            .alignment = self.alignment,
        };
    }
};

/// Stacks its children left to right, each stretched to the full height.
pub const HBoxContainer = struct {
    pub const component_name = "hbox";

    separation: f32 = 8,
    padding: Vec2 = .{},
    alignment: BoxAlign = .start,

    pub fn box(self: HBoxContainer) Box {
        return .{
            .axis = .horizontal,
            .separation = self.separation,
            .padding = self.padding,
            .alignment = self.alignment,
        };
    }
};

/// How `e` stacks its children, or null if it is not a container.
///
/// A container component on a node with no `Control` does nothing: it would
/// have no rectangle to lay anything out inside. Both node types bundle the
/// two together, so this only bites someone who added the component by hand.
/// A node carrying both containers takes the vertical one — arbitrary, but
/// stable, and the same answer every frame.
fn boxOf(world: *const World, e: Entity) ?Box {
    if (world.get(VBoxContainer, e)) |v| return v.box();
    if (world.get(HBoxContainer, e)) |h| return h.box();
    return null;
}

fn firstChild(world: *const World, e: Entity) Entity {
    return if (world.get(Node, e)) |n| n.first_child else .none;
}

fn nextSibling(world: *const World, e: Entity) Entity {
    return if (world.get(Node, e)) |n| n.next_sibling else .none;
}

/// The resolved UI for one frame: every control's rectangle, plus the order
/// they paint in.
///
/// The order is the reason this is a struct rather than a free function. Paint
/// order is tree order, and the tree is walked once here; recovering it later
/// from the component pools is not possible, because a sparse set's dense
/// array is in insertion-and-swap order, not sibling order.
pub const Layout = struct {
    /// Controls in paint order: a parent before its children, siblings as the
    /// scene lists them. Only entities that actually have a `Control`.
    order: std.ArrayList(Entity) = .empty,

    pub const empty: Layout = .{};

    pub fn deinit(self: *Layout, gpa: Allocator) void {
        self.order.deinit(gpa);
        self.* = undefined;
    }

    /// Recomputes every control rectangle against a viewport of `viewport`
    /// pixels.
    ///
    /// `tree.refresh` must have run, which `app.step` does every frame — the
    /// roots come from the depth index.
    ///
    /// A control whose immediate parent has no `Control` is a root for layout
    /// and anchors to the screen, which is the same rule transforms use for a
    /// node parented under a different transform type. A plain `Node` in the
    /// middle of a UI subtree therefore detaches what is below it rather than
    /// passing the rectangle through.
    pub fn build(
        self: *Layout,
        gpa: Allocator,
        tree: *const Hierarchy,
        world: *World,
        viewport: Vec2,
    ) Allocator.Error!void {
        self.order.clearRetainingCapacity();

        const screen: Rect = .{ .position = .{}, .size = viewport };
        for (tree.level(0)) |root| {
            try self.visit(gpa, world, screen, root, screen, true, null);
        }
    }

    /// Depth-first, in sibling order. Recursion is bounded by `max_depth`,
    /// which the hierarchy enforces on every reparent — the same thing the
    /// tree's own subtree walks rely on.
    ///
    /// `slot` is the rectangle a container has already worked out for this
    /// child. When it is set the control's own anchors are not consulted: a
    /// container and an anchor are two answers to the same question, and the
    /// container is the one the parent asked for.
    fn visit(
        self: *Layout,
        gpa: Allocator,
        world: *World,
        screen: Rect,
        e: Entity,
        parent_rect: Rect,
        parent_visible: bool,
        slot: ?Rect,
    ) Allocator.Error!void {
        // What this node's own children will anchor to. A node with no
        // `Control` does not pass its parent's rectangle through: see the rule
        // in `build`.
        var child_rect = screen;
        var child_visible = parent_visible;

        if (world.get(Control, e)) |control| {
            control.rect = slot orelse control.solve(parent_rect);
            control.visible_in_tree = parent_visible and control.visible;
            try self.order.append(gpa, e);

            child_rect = control.rect;
            child_visible = control.visible_in_tree;

            // A container places its own children, so it takes over the walk
            // rather than letting each of them solve anchors.
            if (boxOf(world, e)) |b| {
                return self.layoutBox(gpa, world, screen, e, b, child_rect, child_visible);
            }
        }

        var child = firstChild(world, e);
        while (child != .none) {
            // Read the link before recursing: layout does not mutate the tree,
            // but reading it first costs nothing and keeps that true by shape.
            const next = nextSibling(world, child);
            try self.visit(gpa, world, screen, child, child_rect, child_visible, null);
            child = next;
        }
    }

    /// Stacks a container's children along its axis and recurses into each.
    ///
    /// Two walks of the sibling chain rather than one walk into a list: slots
    /// cannot be handed out until the totals are known, and a linked list is
    /// cheap to walk twice — cheaper than the allocation the alternative would
    /// want on every container, every frame.
    fn layoutBox(
        self: *Layout,
        gpa: Allocator,
        world: *World,
        screen: Rect,
        container: Entity,
        b: Box,
        rect: Rect,
        visible: bool,
    ) Allocator.Error!void {
        const inner = rect.inset(b.padding);
        const axis = b.axis;

        // Pass one: what the visible children ask for, and what share of the
        // leftover they have claimed. A hidden child takes no room at all —
        // leaving a gap where one used to be is never what hiding it meant.
        var count: u32 = 0;
        var natural: f32 = 0;
        var grow: f32 = 0;
        {
            var child = firstChild(world, container);
            while (child != .none) : (child = nextSibling(world, child)) {
                const c = world.get(Control, child) orelse continue;
                if (!c.visible) continue;
                count += 1;
                natural += axis.main(c.natural());
                grow += @max(c.grow, 0);
            }
        }

        const gaps = if (count > 1) b.separation * @as(f32, @floatFromInt(count - 1)) else 0;
        const leftover = @max(axis.main(inner.size) - natural - gaps, 0);

        // Alignment only has something to place when nothing is growing: a run
        // containing any grow consumes the leftover by definition, so there is
        // nothing left over to push around.
        const slack = if (grow > 0) 0 else switch (b.alignment) {
            .start => 0,
            .centre => leftover * 0.5,
            .end => leftover,
        };
        var cursor = axis.main(inner.position) + slack;

        // Pass two: hand each child its slot. Children stretch across the cross
        // axis, which is most of what a box is for — a row of buttons that are
        // not the same height reads as a mistake rather than a choice.
        var child = firstChild(world, container);
        while (child != .none) {
            const next = nextSibling(world, child);

            var slot: ?Rect = null;
            if (world.get(Control, child)) |c| {
                if (c.visible) {
                    var extent = axis.main(c.natural());
                    if (grow > 0) extent += leftover * (@max(c.grow, 0) / grow);

                    const position = axis.vec(cursor, axis.cross(inner.position));
                    const size = axis.vec(extent, axis.cross(inner.size));
                    slot = .init(position.x, position.y, size.x, size.y);

                    cursor += extent + b.separation;
                }
            }

            // Hidden children and non-controls are still walked: their own
            // subtrees need rectangles and `visible_in_tree` either way.
            try self.visit(gpa, world, screen, child, inner, visible, slot);
            child = next;
        }
    }

    /// The control drawn nearest the front at `point`, or `.none`.
    ///
    /// Back to front, because later controls paint over earlier ones and a
    /// click should hit what the eye sees — the same rule `DrawList.pick`
    /// follows, and the reason both walk their list in reverse.
    pub fn pick(self: *const Layout, world: *const World, point: Vec2) Entity {
        var i = self.order.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.order.items[i];
            const control = world.get(Control, e) orelse continue;
            if (!control.visible_in_tree) continue;
            if (control.rect.contains(point)) return e;
        }
        return .none;
    }
};

const testing = std.testing;
const eps = 1e-4;

const Fixture = struct {
    world: World,
    tree: Hierarchy,
    layout: Layout,
    gpa: Allocator,

    fn init(gpa: Allocator) Fixture {
        return .{ .world = .init(gpa), .tree = .empty, .layout = .empty, .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.layout.deinit(self.gpa);
        self.tree.deinit(self.gpa);
        self.world.deinit();
    }

    /// A node with no components beyond its tree links.
    fn plain(self: *Fixture, parent: Entity) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        if (parent != .none) try self.tree.setParent(&self.world, e, parent);
        return e;
    }

    fn control(self: *Fixture, parent: Entity, c: Control) !Entity {
        const e = try self.plain(parent);
        _ = try self.world.add(e, c);
        return e;
    }

    fn vbox(self: *Fixture, parent: Entity, c: Control, b: VBoxContainer) !Entity {
        const e = try self.control(parent, c);
        _ = try self.world.add(e, b);
        return e;
    }

    fn hbox(self: *Fixture, parent: Entity, c: Control, b: HBoxContainer) !Entity {
        const e = try self.control(parent, c);
        _ = try self.world.add(e, b);
        return e;
    }

    /// A child of a box: the cross axis is stretched by the container, so only
    /// one of these two numbers ends up mattering.
    fn item(self: *Fixture, parent: Entity, w: f32, h: f32) !Entity {
        return self.control(parent, .{ .offset_max = .init(w, h) });
    }

    fn run(self: *Fixture, viewport: Vec2) !void {
        try self.tree.refresh(&self.world, self.gpa);
        try self.layout.build(self.gpa, &self.tree, &self.world, viewport);
    }

    fn rectOf(self: *Fixture, e: Entity) Rect {
        return self.world.get(Control, e).?.rect;
    }
};

test {
    testing.refAllDecls(@This());
}

test "zero anchors give a fixed box in the parent's top-left corner" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.control(.none, .{ .offset_min = .init(20, 10), .offset_max = .init(140, 58) });
    try f.run(.init(800, 600));

    try testing.expect(f.rectOf(e).approxEql(.init(20, 10, 120, 48), eps));

    // And it does not move when the window does, which is the point of a
    // corner-pinned control.
    try f.run(.init(1920, 1080));
    try testing.expect(f.rectOf(e).approxEql(.init(20, 10, 120, 48), eps));
}

test "spread anchors stretch with the parent and offsets become margins" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const e = try f.control(.none, .{
        .anchor_max = .init(1, 1),
        .offset_min = .init(16, 16),
        .offset_max = .init(-16, -16),
    });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(e).approxEql(.init(16, 16, 768, 568), eps));

    try f.run(.init(400, 300));
    try testing.expect(f.rectOf(e).approxEql(.init(16, 16, 368, 268), eps));
}

test "an anchor of one pins to the far edge" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Top-right: both anchors at x=1, offsets measuring leftward from it.
    const corner = try f.control(.none, .{
        .anchor_min = .init(1, 0),
        .anchor_max = .init(1, 0),
        .offset_min = .init(-120, 8),
        .offset_max = .init(-8, 40),
    });
    // A full-width strip along the bottom.
    const strip = try f.control(.none, .{
        .anchor_min = .init(0, 1),
        .anchor_max = .init(1, 1),
        .offset_min = .init(0, -32),
        .offset_max = .init(0, 0),
    });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(corner).approxEql(.init(680, 8, 112, 32), eps));
    try testing.expect(f.rectOf(strip).approxEql(.init(0, 568, 800, 32), eps));

    try f.run(.init(1000, 500));
    try testing.expect(f.rectOf(corner).approxEql(.init(880, 8, 112, 32), eps));
    try testing.expect(f.rectOf(strip).approxEql(.init(0, 468, 1000, 32), eps));
}

test "a child anchors to its parent's rectangle, not the screen" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.control(.none, .{
        .offset_min = .init(100, 50),
        .offset_max = .init(500, 250),
    });
    // Centred in the parent: anchors at the middle, offsets a half-size either
    // way.
    const child = try f.control(parent, .{
        .anchor_min = .init(0.5, 0.5),
        .anchor_max = .init(0.5, 0.5),
        .offset_min = .init(-40, -20),
        .offset_max = .init(40, 20),
    });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(parent).approxEql(.init(100, 50, 400, 200), eps));
    // Parent centre is (300, 150), so the child spans 80x40 around it.
    try testing.expect(f.rectOf(child).approxEql(.init(260, 130, 80, 40), eps));
}

test "a control under a non-control parent anchors to the screen" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // The usual scene shape: a plain Node root with UI hanging off it.
    const root = try f.plain(.none);
    const e = try f.control(root, .{ .anchor_max = .init(1, 1), .offset_max = .zero });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(e).approxEql(.init(0, 0, 800, 600), eps));
}

test "an over-inset control collapses in place rather than inverting" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Margins larger than the parent: the far corner lands behind the near one.
    const e = try f.control(.none, .{
        .anchor_max = .init(1, 1),
        .offset_min = .init(500, 400),
        .offset_max = .init(-500, -400),
    });

    try f.run(.init(800, 600));
    const r = f.rectOf(e);
    try testing.expect(r.position.approxEql(.init(500, 400), eps));
    try testing.expect(r.size.approxEql(.zero, eps));
}

test "hiding a control hides everything under it" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const parent = try f.control(.none, .{ .visible = false });
    const child = try f.control(parent, .{});
    const grandchild = try f.control(child, .{});

    try f.run(.init(800, 600));

    // The authored flag is untouched; only the effective one goes false.
    try testing.expect(f.world.get(Control, child).?.visible);
    try testing.expect(!f.world.get(Control, parent).?.visible_in_tree);
    try testing.expect(!f.world.get(Control, child).?.visible_in_tree);
    try testing.expect(!f.world.get(Control, grandchild).?.visible_in_tree);

    // A hidden control still gets a rectangle, so showing it again needs no
    // second pass — and so the inspector has something to display.
    try testing.expect(f.rectOf(child).size.approxEql(.init(120, 48), eps));

    f.world.get(Control, parent).?.visible = true;
    try f.run(.init(800, 600));
    try testing.expect(f.world.get(Control, grandchild).?.visible_in_tree);
}

test "paint order is parents before children, siblings in tree order" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.control(.none, .{});
    const first = try f.control(root, .{});
    const second = try f.control(root, .{});
    const nested = try f.control(first, .{});

    try f.run(.init(800, 600));

    // A panel has to be painted before whatever sits on it, and the second
    // sibling over the first — which is exactly the order the scene lists.
    try testing.expectEqualSlices(
        Entity,
        &.{ root, first, nested, second },
        f.layout.order.items,
    );
}

test "only controls make it into the paint order" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const root = try f.plain(.none);
    const middle = try f.plain(root);
    const e = try f.control(middle, .{});

    try f.run(.init(800, 600));
    try testing.expectEqualSlices(Entity, &.{e}, f.layout.order.items);
}

test "the layout is rebuilt, not accumulated" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    _ = try f.control(.none, .{});
    try f.run(.init(800, 600));
    try f.run(.init(800, 600));
    try testing.expectEqual(@as(usize, 1), f.layout.order.items.len);
}

test "picking hits the front-most visible control" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const back = try f.control(.none, .{ .offset_max = .init(200, 200) });
    const front = try f.control(.none, .{
        .offset_min = .init(50, 50),
        .offset_max = .init(150, 150),
    });

    try f.run(.init(800, 600));

    // Where they overlap the later one wins; outside it, the earlier one.
    try testing.expectEqual(front, f.layout.pick(&f.world, .init(100, 100)));
    try testing.expectEqual(back, f.layout.pick(&f.world, .init(20, 20)));
    try testing.expectEqual(Entity.none, f.layout.pick(&f.world, .init(400, 400)));

    // A hidden control is not clickable, and the one behind it takes over.
    f.world.get(Control, front).?.visible = false;
    try f.run(.init(800, 600));
    try testing.expectEqual(back, f.layout.pick(&f.world, .init(100, 100)));
}

test "a texture rect places its picture by stretch mode" {
    const rect: Rect = .init(0, 0, 200, 100);
    const natural: Vec2 = .init(50, 50);

    const stretched: TextureRect = .{ .stretch = .stretch };
    try testing.expect(stretched.place(rect, natural).approxEql(rect, eps));

    // Own size, from the top-left.
    const kept: TextureRect = .{ .stretch = .keep };
    try testing.expect(kept.place(rect, natural).approxEql(.init(0, 0, 50, 50), eps));

    // Height is the tighter fit, so it scales to 100x100 and centres across.
    const aspect: TextureRect = .{ .stretch = .keep_aspect };
    try testing.expect(aspect.place(rect, natural).approxEql(.init(50, 0, 100, 100), eps));
}

test "an unknown texture size falls back to filling the rectangle" {
    const rect: Rect = .init(10, 10, 80, 40);
    // Rather than drawing nothing: a control that vanishes because an image
    // has not loaded yet reads as a bug in the layout.
    for ([_]Stretch{ .stretch, .keep, .keep_aspect }) |mode| {
        const tex: TextureRect = .{ .stretch = mode };
        try testing.expect(tex.place(rect, null).approxEql(rect, eps));
        try testing.expect(tex.place(rect, .zero).approxEql(rect, eps));
    }
}

test "a UI subtree round-trips through the scene format" {
    const gpa = testing.allocator;
    const loader = scene.loader;
    const reg = scene.builtin_registry;

    // Every field kind a control has: anchors and offsets as vec2s, the label's
    // alignment as an enum name, and the computed rect skipped entirely.
    //
    // Written in canonical form — components in registry order, which puts
    // `label` before `control` because `Label` was registered first. Authoring
    // order does not matter on the way in; this is what comes back out.
    const source =
        \\[node type="Panel" name="HUD"]
        \\control/anchor_max = (1, 0)
        \\control/offset_max = (0, 56)
        \\panel/color = (0.1, 0.1, 0.15, 0.9)
        \\
        \\[node type="UILabel" name="Score" parent="."]
        \\label/text = "Score"
        \\label/alignment = "right"
        \\label/valign = "middle"
        \\control/anchor_min = (1, 0)
        \\control/anchor_max = (1, 1)
        \\control/offset_min = (-160, 0)
        \\control/offset_max = (-16, 0)
        \\
    ;

    var world: World = .init(gpa);
    defer world.deinit();
    var tree: Hierarchy = .empty;
    defer tree.deinit(gpa);

    var diag: scene.format.Diagnostic = .{};
    var loaded = try loader.loadSource(gpa, &world, &tree, reg, source, &diag);
    defer loaded.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try loader.save(gpa, &world, reg, loaded.root, &out.writer);
    const written = out.written();

    // Byte-identical: the saver writes only what differs from a fresh
    // component, so `rect` and `visible_in_tree` must not appear — they are
    // rewritten every frame and would change with the window size.
    try testing.expectEqualStrings(source, written);
    try testing.expect(std.mem.indexOf(u8, written, "rect") == null);
    try testing.expect(std.mem.indexOf(u8, written, "visible_in_tree") == null);

    // And the values really made it in, rather than the file agreeing with
    // itself about nothing.
    var layout: Layout = .empty;
    defer layout.deinit(gpa);
    try tree.refresh(&world, gpa);
    try layout.build(gpa, &tree, &world, .init(800, 600));

    try testing.expect(world.get(Control, loaded.root).?.rect.approxEql(.init(0, 0, 800, 56), eps));

    const score = loaded.paths.get("Score").?;
    try testing.expect(world.get(Control, score).?.rect.approxEql(.init(640, 0, 144, 56), eps));
}

// --- containers ----------------------------------------------------------

test "a VBox stacks its children down the axis and stretches them across it" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{});
    // The authored width is ignored: a VBox child spans the container.
    const a = try f.item(box, 120, 40);
    const b = try f.item(box, 90, 40);
    const c = try f.item(box, 200, 40);

    try f.run(.init(800, 600));

    // 40 tall each, 8 apart, all 300 wide.
    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 300, 40), eps));
    try testing.expect(f.rectOf(b).approxEql(.init(0, 48, 300, 40), eps));
    try testing.expect(f.rectOf(c).approxEql(.init(0, 96, 300, 40), eps));
}

test "an HBox is the same thing along the other axis" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.hbox(.none, .{ .offset_max = .init(400, 60) }, .{ .separation = 10 });
    const a = try f.item(box, 100, 25);
    const b = try f.item(box, 80, 999);

    try f.run(.init(800, 600));

    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 100, 60), eps));
    try testing.expect(f.rectOf(b).approxEql(.init(110, 0, 80, 60), eps));
}

test "padding insets the content area on both sides" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{ .padding = .init(16, 24) });
    const a = try f.item(box, 0, 40);
    const b = try f.item(box, 0, 40);

    try f.run(.init(800, 600));

    // 16 off each side leaves 268 of width; 24 off the top starts the run.
    try testing.expect(f.rectOf(a).approxEql(.init(16, 24, 268, 40), eps));
    try testing.expect(f.rectOf(b).approxEql(.init(16, 72, 268, 40), eps));
}

test "grow shares out the leftover space" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{});
    const head = try f.item(box, 0, 40);
    const body = try f.control(box, .{ .offset_max = .init(0, 40), .grow = 1 });
    const foot = try f.item(box, 0, 40);

    try f.run(.init(800, 600));

    // 400 less three 40s and two 8s leaves 264, all of it to the one that grows.
    try testing.expect(f.rectOf(head).approxEql(.init(0, 0, 300, 40), eps));
    try testing.expect(f.rectOf(body).approxEql(.init(0, 48, 300, 304), eps));
    try testing.expect(f.rectOf(foot).approxEql(.init(0, 360, 300, 40), eps));

    // The run ends exactly at the container's edge, which is the property that
    // makes this worth having over hand-computed offsets.
    try testing.expectApproxEqAbs(@as(f32, 400), f.rectOf(foot).max().y, eps);
}

test "grow is a weight, not a flag" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 308) }, .{});
    const one = try f.control(box, .{ .offset_max = .zero, .grow = 1 });
    const two = try f.control(box, .{ .offset_max = .zero, .grow = 2 });

    try f.run(.init(800, 600));

    // 308 less one 8 gap is 300, split one-third / two-thirds.
    try testing.expectApproxEqAbs(@as(f32, 100), f.rectOf(one).size.y, eps);
    try testing.expectApproxEqAbs(@as(f32, 200), f.rectOf(two).size.y, eps);
    try testing.expectApproxEqAbs(@as(f32, 108), f.rectOf(two).position.y, eps);
}

test "alignment places a run that does not fill the container" {
    // Three 40s and two 8s is a 136-tall run in a 400-tall box, so there are
    // 264 pixels for the alignment to decide what to do with.
    const cases = [_]struct { alignment: BoxAlign, top: f32 }{
        .{ .alignment = .start, .top = 0 },
        .{ .alignment = .centre, .top = 132 },
        .{ .alignment = .end, .top = 264 },
    };

    for (cases) |case| {
        var f: Fixture = .init(testing.allocator);
        defer f.deinit();

        const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{ .alignment = case.alignment });
        const first = try f.item(box, 0, 40);
        _ = try f.item(box, 0, 40);
        const last = try f.item(box, 0, 40);

        try f.run(.init(800, 600));

        try testing.expectApproxEqAbs(case.top, f.rectOf(first).position.y, eps);
        try testing.expectApproxEqAbs(case.top + 96, f.rectOf(last).position.y, eps);
    }
}

test "a growing run leaves alignment nothing to do" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // `end` would push the run down by the leftover — but growing consumed it,
    // so the run still starts at the top.
    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{ .alignment = .end });
    const a = try f.item(box, 0, 40);
    const b = try f.control(box, .{ .offset_max = .init(0, 40), .grow = 1 });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 300, 40), eps));
    try testing.expectApproxEqAbs(@as(f32, 400), f.rectOf(b).max().y, eps);
}

test "a hidden child takes no room and leaves no gap" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{});
    const a = try f.item(box, 0, 40);
    const gone = try f.control(box, .{ .offset_max = .init(0, 40), .visible = false });
    const c = try f.item(box, 0, 40);

    try f.run(.init(800, 600));

    // The third child moves up into the second's place, rather than a hole
    // being left where the hidden one used to be.
    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 300, 40), eps));
    try testing.expect(f.rectOf(c).approxEql(.init(0, 48, 300, 40), eps));
    try testing.expect(!f.world.get(Control, gone).?.visible_in_tree);

    // Showing it again puts it back in the flow.
    f.world.get(Control, gone).?.visible = true;
    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(gone).approxEql(.init(0, 48, 300, 40), eps));
    try testing.expect(f.rectOf(c).approxEql(.init(0, 96, 300, 40), eps));
}

test "a container overrides its children's anchors" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    const box = try f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{});
    // Anchors that would fill the parent outright. Inside a container they say
    // nothing; the offsets are read as a natural size instead.
    const a = try f.control(box, .{
        .anchor_min = .init(0.5, 0.5),
        .anchor_max = .init(1, 1),
        .offset_max = .init(0, 40),
    });

    try f.run(.init(800, 600));
    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 300, 40), eps));
}

test "containers nest" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // A column with a header and a row of buttons filling the rest.
    const column = try f.vbox(.none, .{ .offset_max = .init(400, 200) }, .{});
    _ = try f.item(column, 0, 40);
    const row = try f.hbox(column, .{ .offset_max = .init(0, 40), .grow = 1 }, .{ .separation = 8 });
    const left = try f.item(row, 100, 0);
    const right = try f.item(row, 60, 0);

    try f.run(.init(800, 600));

    // The row got the leftover: 200 less 40 less one 8 gap is 152 tall.
    try testing.expect(f.rectOf(row).approxEql(.init(0, 48, 400, 152), eps));
    // And its own children stack across it, full height of the row.
    try testing.expect(f.rectOf(left).approxEql(.init(0, 48, 100, 152), eps));
    try testing.expect(f.rectOf(right).approxEql(.init(108, 48, 60, 152), eps));
}

test "a container component without a control does nothing" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Not reachable through the node types, which bundle the two — but adding
    // the component by hand in the inspector is one click.
    const bare = try f.plain(.none);
    _ = try f.world.add(bare, VBoxContainer{});
    const child = try f.control(bare, .{ .offset_min = .init(30, 30), .offset_max = .init(90, 70) });

    try f.run(.init(800, 600));

    // The child solved its own anchors against the screen, as it would under
    // any other node with no rectangle to offer.
    try testing.expect(f.rectOf(child).approxEql(.init(30, 30, 60, 40), eps));
}

test "an overfull container clamps rather than overlapping backwards" {
    var f: Fixture = .init(testing.allocator);
    defer f.deinit();

    // Three 100-tall children in a 120-tall box: there is no leftover, and a
    // negative one must not pull the run upwards.
    const box = try f.vbox(.none, .{ .offset_max = .init(300, 120) }, .{ .alignment = .centre });
    const a = try f.item(box, 0, 100);
    const b = try f.item(box, 0, 100);

    try f.run(.init(800, 600));

    // Starts at the top and overflows downward, which is visible and fixable.
    try testing.expect(f.rectOf(a).approxEql(.init(0, 0, 300, 100), eps));
    try testing.expect(f.rectOf(b).approxEql(.init(0, 108, 300, 100), eps));
}

test "containers round-trip through the scene format" {
    const gpa = testing.allocator;

    const source =
        \\[node type="VBoxContainer" name="Menu"]
        \\control/offset_max = (240, 300)
        \\vbox/separation = 12
        \\vbox/padding = (16, 16)
        \\vbox/alignment = "centre"
        \\
        \\[node type="Panel" name="Play" parent="."]
        \\control/offset_max = (0, 44)
        \\
        \\[node type="Panel" name="Quit" parent="."]
        \\control/offset_max = (0, 44)
        \\control/grow = 1
        \\
    ;

    var world: World = .init(gpa);
    defer world.deinit();
    var tree: Hierarchy = .empty;
    defer tree.deinit(gpa);

    var diag: scene.format.Diagnostic = .{};
    var loaded = try scene.loader.loadSource(gpa, &world, &tree, scene.builtin_registry, source, &diag);
    defer loaded.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try scene.loader.save(gpa, &world, scene.builtin_registry, loaded.root, &out.writer);
    try testing.expectEqualStrings(source, out.written());

    var layout: Layout = .empty;
    defer layout.deinit(gpa);
    try tree.refresh(&world, gpa);
    try layout.build(gpa, &tree, &world, .init(800, 600));

    // Padding 16 leaves a 208x268 content area; Quit takes the leftover, so
    // the run fills it and the alignment has nothing to place.
    const play = loaded.paths.get("Play").?;
    const quit = loaded.paths.get("Quit").?;
    try testing.expect(world.get(Control, play).?.rect.approxEql(.init(16, 16, 208, 44), eps));
    try testing.expect(world.get(Control, quit).?.rect.approxEql(.init(16, 72, 208, 212), eps));
}

// --- buttons -------------------------------------------------------------

/// A fixture plus the pointer state a click needs to survive between frames.
const Clicker = struct {
    f: Fixture,
    interaction: Interaction = .idle,
    viewport: Vec2 = .init(800, 600),

    fn init(gpa: Allocator) Clicker {
        return .{ .f = .init(gpa) };
    }

    fn deinit(self: *Clicker) void {
        self.f.deinit();
    }

    fn button(self: *Clicker, parent: Entity, c: Control) !Entity {
        const e = try self.f.control(parent, c);
        _ = try self.f.world.add(e, Button{});
        return e;
    }

    /// One frame: dispatch the pointer against the previous layout, then lay
    /// out again — the order the runtime uses.
    fn frame(self: *Clicker, at: Vec2, down: bool) !void {
        self.interaction.update(&self.f.world, &self.f.layout, .{ .position = at, .down = down });
        try self.f.run(self.viewport);
    }

    fn state(self: *Clicker, e: Entity) *Button {
        return self.f.world.get(Button, e).?;
    }
};

test "a button hovers when the pointer is over it" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_min = .init(100, 100), .offset_max = .init(200, 140) });

    // The first frame has no previous layout to test against, which is right:
    // nothing was on screen to point at yet.
    try c.frame(.init(150, 120), false);
    try testing.expect(!c.state(b).hovered);

    try c.frame(.init(150, 120), false);
    try testing.expect(c.state(b).hovered);
    try testing.expectEqual(c.state(b).hover, c.state(b).color());

    try c.frame(.init(10, 10), false);
    try testing.expect(!c.state(b).hovered);
    try testing.expectEqual(c.state(b).normal, c.state(b).color());
}

test "press then release on the same button is a click" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(200, 100) });
    const on: Vec2 = .init(100, 50);

    try c.frame(on, false);
    try c.frame(on, false);
    try testing.expect(!c.state(b).clicked);

    // Press: held and drawn pressed, but not yet a click.
    try c.frame(on, true);
    try testing.expect(c.state(b).held);
    try testing.expect(!c.state(b).clicked);
    try testing.expectEqual(c.state(b).pressed, c.state(b).color());

    // Still down the next frame: still not a click.
    try c.frame(on, true);
    try testing.expect(!c.state(b).clicked);

    // Release completes it.
    try c.frame(on, false);
    try testing.expect(c.state(b).clicked);
    try testing.expect(!c.state(b).held);

    // And it lasts exactly one frame, so a script cannot see it twice.
    try c.frame(on, false);
    try testing.expect(!c.state(b).clicked);
}

test "releasing away from the button cancels the click" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(200, 100) });
    const on: Vec2 = .init(100, 50);
    const off: Vec2 = .init(600, 400);

    try c.frame(on, false);
    try c.frame(on, false);
    try c.frame(on, true);

    // Dragged off while held: still held, but it pops back out, because the
    // pressed colour is the promise that releasing here will activate it.
    try c.frame(off, true);
    try testing.expect(c.state(b).held);
    try testing.expect(!c.state(b).hovered);
    try testing.expectEqual(c.state(b).normal, c.state(b).color());

    try c.frame(off, false);
    try testing.expect(!c.state(b).clicked);

    // Coming back before releasing is still a click — that is the whole point
    // of remembering which button took the press.
    try c.frame(on, true);
    try c.frame(off, true);
    try c.frame(on, true);
    try c.frame(on, false);
    try testing.expect(c.state(b).clicked);
}

test "a press that starts off a button never arms it" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(200, 100) });

    try c.frame(.init(600, 400), false);
    try c.frame(.init(600, 400), true);
    // Dragging onto a button mid-press must not press it: the press was not
    // aimed here, and letting go would activate something never pointed at.
    try c.frame(.init(100, 50), true);
    try testing.expect(!c.state(b).held);

    try c.frame(.init(100, 50), false);
    try testing.expect(!c.state(b).clicked);
}

test "a control in front takes the click" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(400, 300) });
    // A later sibling covering it: painted after, so it picks first.
    _ = try c.f.control(.none, .{ .offset_max = .init(400, 300) });

    const on: Vec2 = .init(200, 150);
    try c.frame(on, false);
    try c.frame(on, false);
    try testing.expect(!c.state(b).hovered);

    try c.frame(on, true);
    try c.frame(on, false);
    try testing.expect(!c.state(b).clicked);
}

test "a button inside a container is still clickable through it" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    // The container's rectangle covers its children, but a parent is always
    // painted before them, so picking back to front finds the child first.
    const box = try c.f.vbox(.none, .{ .offset_max = .init(300, 400) }, .{});
    const b = try c.button(box, .{ .offset_max = .init(0, 44) });

    const on: Vec2 = .init(150, 20);
    try c.frame(on, false);
    try c.frame(on, false);
    try testing.expect(c.state(b).hovered);

    try c.frame(on, true);
    try c.frame(on, false);
    try testing.expect(c.state(b).clicked);
}

test "a hidden button cannot be hovered or clicked" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(200, 100), .visible = false });
    const on: Vec2 = .init(100, 50);

    try c.frame(on, false);
    try c.frame(on, false);
    try testing.expect(!c.state(b).hovered);

    try c.frame(on, true);
    try c.frame(on, false);
    try testing.expect(!c.state(b).clicked);
}

test "hiding a button mid-press drops it rather than firing on release" {
    var c: Clicker = .init(testing.allocator);
    defer c.deinit();

    const b = try c.button(.none, .{ .offset_max = .init(200, 100) });
    const on: Vec2 = .init(100, 50);

    try c.frame(on, false);
    try c.frame(on, false);
    try c.frame(on, true);
    try testing.expect(c.state(b).held);

    // A script that hides the dialog while the pointer is still down must not
    // then get a click out of the release.
    c.f.world.get(Control, b).?.visible = false;
    try c.frame(on, true);
    try c.frame(on, false);
    try testing.expect(!c.state(b).clicked);
}

test "buttons round-trip without their pointer state" {
    const gpa = testing.allocator;

    const source =
        \\[node type="Button" name="Play"]
        \\label/text = "Play"
        \\label/alignment = "centre"
        \\label/valign = "middle"
        \\control/offset_max = (160, 44)
        \\button/normal = (0.2, 0.4, 0.7, 1)
        \\
    ;

    var world: World = .init(gpa);
    defer world.deinit();
    var tree: Hierarchy = .empty;
    defer tree.deinit(gpa);

    var diag: scene.format.Diagnostic = .{};
    var loaded = try scene.loader.loadSource(gpa, &world, &tree, scene.builtin_registry, source, &diag);
    defer loaded.deinit(gpa);

    // Pretend the pointer had been all over it before the save.
    const b = world.get(Button, loaded.root).?;
    b.hovered = true;
    b.held = true;
    b.clicked = true;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try scene.loader.save(gpa, &world, scene.builtin_registry, loaded.root, &out.writer);

    try testing.expectEqualStrings(source, out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "hovered") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "clicked") == null);
}
