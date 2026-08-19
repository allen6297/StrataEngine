//! Scripts on entities: the `Script` component and the system that runs it.
//!
//! A script attaches to a node like any other component. Once per frame the
//! system walks every entity carrying one and calls `_process(delta)` on it.
//!
//! **Each entity gets its own VM Session.** A Session owns its module globals,
//! and those globals are the script instance's state — two crates running the
//! same script need separate ones. That is RoseGold's recommended shape for
//! exactly this case.
//!
//! **Scripts reach the engine only through host functions.** They cannot see
//! the world, the entity list, or anything else; the host context is bound to
//! one entity, so a script can move itself and nothing else. Widening that is a
//! deliberate act of adding a host function, not an accident of exposure.
//!
//! The component compiles and serialises whether or not RoseGold was linked in
//! — a scene with scripts must round-trip through an engine built with
//! `-Dscripting=false`. Only the system needs the VM, so only the system is
//! swapped out.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("ecs.zig");
const math = @import("math.zig");
const platform = @import("platform.zig");
const render = @import("render.zig");
const ui = @import("ui.zig");
const scene = @import("scene.zig");
const scripting = @import("scripting.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Transform2D = scene.Transform2D;
const ColorRect = render.ColorRect;
const Name = scene.path.Name;

/// Names the script to run. `instance` is runtime state, so it never reaches a
/// scene file.
pub const Script = struct {
    pub const skip_fields = .{"instance"};

    /// Pack entry or file path, e.g. `"spin.rg"`.
    source: []const u8 = "",
    /// Created by the system on first sight of this entity. Opaque here so the
    /// component does not drag the VM into builds without it.
    instance: ?*anyopaque = null,
};

/// Where the system finds script source. The runtime reads from a mounted
/// pack; the editor reads from disk.
pub const Sources = struct {
    ctx: ?*anyopaque = null,
    /// Returns borrowed source for `name`, or null when there is none.
    lookup: *const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8,
};

/// Where script problems go. A compile error or a fault belongs in front of
/// whoever is editing the script — the editor's output panel — not on stderr,
/// so the system reports rather than logs. Defaults to `std.log` for the
/// runtime, which has nowhere better to put it.
pub const Reporter = struct {
    /// What a script said, versus what went wrong with it. A `print` is not a
    /// failure and must not read like one.
    pub const Level = enum { output, err };

    ctx: ?*anyopaque = null,
    report: *const fn (ctx: ?*anyopaque, level: Level, message: []const u8) void,
};

pub const Options = struct {
    sources: Sources,
    reporter: ?Reporter = null,
    /// Where `destroy_self` queues its work. Structural changes cannot happen
    /// while the system is walking the script pool, so without one that host
    /// function is unavailable rather than unsafe.
    commands: ?*scene.CommandBuffer = null,
};

pub const System = if (scripting.available) LiveSystem else StubSystem;

/// What the engine does with scripts when RoseGold was not linked in: nothing,
/// but without any caller needing to know.
const StubSystem = struct {
    pub fn init(gpa: Allocator, world: *World, options: Options) StubSystem {
        _ = gpa;
        _ = world;
        _ = options;
        return .{};
    }
    pub fn deinit(self: *StubSystem) void {
        self.* = undefined;
    }
    pub fn step(self: *StubSystem, delta: f32) void {
        _ = self;
        _ = delta;
    }
    pub fn failures(self: *const StubSystem) usize {
        _ = self;
        return 0;
    }
};

const LiveSystem = struct {
    const rg = scripting.rg;
    const parser = scripting.parser;

    gpa: Allocator,
    world: *World,
    sources: Sources,
    reporter: ?Reporter,
    commands: ?*scene.CommandBuffer,
    instances: std.ArrayList(*Instance) = .empty,
    /// Scripts that failed to load or ran into a fault and were switched off.
    failed: usize = 0,
    /// Text a script has written into a `Label`, one owned buffer per node.
    ///
    /// A label's text is normally borrowed from the scene arena, which a
    /// script cannot write into. Reusing one buffer per node rather than
    /// appending is what keeps a score updated every frame from growing
    /// without bound — the obvious arena would leak a string a second.
    texts: std.AutoHashMapUnmanaged(Entity, std.ArrayList(u8)) = .empty,

    /// Bound to one entity. A host function gets this and nothing wider, which
    /// is what keeps a script to its own node.
    const Context = struct {
        world: *World,
        entity: Entity,
        system: *LiveSystem,
    };

    /// Routes a script's `print` to the same place its errors go.
    fn printLine(ctx: ?*anyopaque, text: []const u8) void {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return));
        // RoseGold hands over a whole line including its newline; the reporter
        // deals in messages, so trim it.
        const trimmed = std.mem.trimEnd(u8, text, "\n");
        context.system.say(.output, "{s}", .{trimmed});
    }

    const Instance = struct {
        session: *rg.Session,
        /// The parsed AST. Kept alive for the Session's lifetime rather than
        /// assuming compilation copied everything out of its arena.
        tree: parser.Tree,
        context: Context,
        process: ?rg.FnHandle,
    };

    pub fn init(gpa: Allocator, world: *World, options: Options) LiveSystem {
        return .{
            .gpa = gpa,
            .world = world,
            .sources = options.sources,
            .reporter = options.reporter,
            .commands = options.commands,
        };
    }

    /// Formats into a stack buffer: a report must never be the thing that
    /// fails, and a truncated message beats no message.
    fn say(
        self: *LiveSystem,
        level: Reporter.Level,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, fmt, args) catch
            "script message too long to format";
        if (self.reporter) |r| {
            r.report(r.ctx, level, text);
        } else switch (level) {
            .output => std.log.info("{s}", .{text}),
            .err => std.log.err("{s}", .{text}),
        }
    }

    fn report(self: *LiveSystem, comptime fmt: []const u8, args: anytype) void {
        self.say(.err, fmt, args);
    }

    pub fn deinit(self: *LiveSystem) void {
        for (self.instances.items) |instance| self.destroy(instance);
        self.instances.deinit(self.gpa);

        var texts = self.texts.valueIterator();
        while (texts.next()) |buffer| buffer.deinit(self.gpa);
        self.texts.deinit(self.gpa);
        self.* = undefined;
    }

    fn destroy(self: *LiveSystem, instance: *Instance) void {
        instance.session.deinit();
        instance.tree.arena.deinit();
        self.gpa.destroy(instance);
    }

    pub fn failures(self: *const LiveSystem) usize {
        return self.failed;
    }

    /// Loads any new scripts, then calls `_process(delta)` on every live one.
    ///
    /// A script that faults is switched off rather than retried every frame:
    /// the same error sixty times a second is noise, and a half-broken script
    /// mutating the world is worse than one that stopped.
    pub fn step(self: *LiveSystem, delta: f32) void {
        self.pruneDead();
        const pool = self.world.pool(Script) orelse return;

        for (pool.entities(), pool.values()) |entity, *script| {
            if (script.instance != null) continue;
            if (script.source.len == 0) continue;
            script.instance = self.load(entity, script.source) orelse {
                self.failed += 1;
                // Marked so the failure is not retried. The component still
                // names its source, so the editor can show what was meant.
                script.source = "";
                continue;
            };
        }

        for (self.instances.items) |instance| {
            const handle = instance.process orelse continue;
            _ = instance.session.call(handle, &.{rg.floatValue(delta)}) catch {
                instance.process = null;
                self.failed += 1;
                if (instance.session.lastError()) |err| {
                    self.report("script {d}:{d}: {s}", .{ err.line, err.col, err.message });
                }
                continue;
            };
        }
    }

    /// Drops instances whose entity is gone — destroyed by a script, by the
    /// editor, or by anything else. Without this a Session outlives its node
    /// and its host functions start failing against a dead handle.
    fn pruneDead(self: *LiveSystem) void {
        var i = self.instances.items.len;
        while (i > 0) {
            i -= 1;
            const instance = self.instances.items[i];
            if (self.world.isAlive(instance.context.entity)) continue;
            self.destroy(instance);
            _ = self.instances.swapRemove(i);
        }
    }

    fn load(self: *LiveSystem, entity: Entity, name: []const u8) ?*anyopaque {
        const source = self.sources.lookup(self.sources.ctx, name) orelse {
            self.report("script: no source named '{s}'", .{name});
            return null;
        };

        const instance = self.gpa.create(Instance) catch return null;
        var ok = false;
        defer if (!ok) self.gpa.destroy(instance);

        instance.tree = parser.parse(self.gpa, source) catch {
            self.report("script '{s}': out of memory while parsing", .{name});
            return null;
        };
        var tree_ok = false;
        defer if (!tree_ok) instance.tree.arena.deinit();

        if (instance.tree.diagnostics.len > 0) {
            for (instance.tree.diagnostics) |d| {
                self.report("script '{s}' {d}:{d}: {s}", .{ name, d.line, d.col, d.message });
            }
            return null;
        }

        instance.context = .{ .world = self.world, .entity = entity, .system = self };
        instance.session = rg.Session.init(self.gpa, &instance.context) catch return null;
        var session_ok = false;
        defer if (!session_ok) instance.session.deinit();

        // Script output belongs wherever script errors go, not on stdout.
        instance.session.setPrint(printLine, &instance.context);

        // Registration has to precede load: natives are injected as the module
        // loads, so anything added afterwards would be invisible to it.
        inline for (host_functions) |host| {
            instance.session.registerHost(host.name, host.func) catch return null;
        }

        instance.session.load(&.{.{ .module = instance.tree.module }}) catch |err| {
            switch (err) {
                error.Compile => for (instance.session.compileDiagnostics()) |d| {
                    self.report("script '{s}' {d}:{d}: {s}", .{ name, d.line, d.col, d.message });
                },
                error.Runtime => if (instance.session.lastError()) |e| {
                    self.report("script '{s}' {d}:{d}: {s}", .{ name, e.line, e.col, e.message });
                },
                error.OutOfMemory => self.report("script '{s}': out of memory", .{name}),
            }
            return null;
        };

        instance.process = instance.session.resolve("_process");

        self.instances.append(self.gpa, instance) catch return null;
        ok = true;
        tree_ok = true;
        session_ok = true;
        return instance;
    }

    // --- host functions --------------------------------------------------
    //
    // The whole surface a script gets. Each reads the bound entity out of the
    // context, so none of them can touch another node.

    const Host = struct { name: []const u8, func: rg.HostFn };

    const host_functions = [_]Host{
        // Transform, on the script's own node.
        .{ .name = "get_x", .func = getX },
        .{ .name = "get_y", .func = getY },
        .{ .name = "set_pos", .func = setPos },
        .{ .name = "translate", .func = translate },
        .{ .name = "get_rotation", .func = getRotation },
        .{ .name = "set_rotation", .func = setRotation },
        .{ .name = "rotate", .func = rotate },
        .{ .name = "get_scale_x", .func = getScaleX },
        .{ .name = "get_scale_y", .func = getScaleY },
        .{ .name = "set_scale", .func = setScale },
        // Where the node ended up after the hierarchy was applied. Read-only:
        // the world transform is derived, so writing it would be overwritten by
        // the next propagation.
        .{ .name = "get_world_x", .func = getWorldX },
        .{ .name = "get_world_y", .func = getWorldY },
        // Identity.
        .{ .name = "get_name", .func = getName },
        // Appearance, when the node has a ColorRect.
        .{ .name = "get_size_x", .func = getSizeX },
        .{ .name = "get_size_y", .func = getSizeY },
        .{ .name = "set_size", .func = setSize },
        .{ .name = "set_color", .func = setColor },
        // Input.
        .{ .name = "is_key_down", .func = isKeyDown },
        // Lifetime.
        .{ .name = "destroy_self", .func = destroySelf },
        // UI. Each comes in a plain form acting on the script's own node and
        // an `_at` form taking a node path, because the two shapes a UI script
        // takes are "attached to the button" and "attached to the panel,
        // watching its buttons" — and the second is the one that keeps a menu
        // in a single script.
        .{ .name = "is_pressed", .func = isPressed },
        .{ .name = "is_pressed_at", .func = isPressedAt },
        .{ .name = "is_hovered", .func = isHovered },
        .{ .name = "is_hovered_at", .func = isHoveredAt },
        .{ .name = "set_text", .func = setText },
        .{ .name = "set_text_at", .func = setTextAt },
        .{ .name = "set_visible", .func = setVisible },
        .{ .name = "set_visible_at", .func = setVisibleAt },
    };

    /// Points a node's `Label` at an owned copy of `text`.
    ///
    /// Silent on failure: a script that cannot allocate should leave the old
    /// caption up rather than take the frame down.
    fn writeText(self: *LiveSystem, e: Entity, text: []const u8) void {
        const label = self.world.get(render.Label, e) orelse return;

        const slot = self.texts.getOrPut(self.gpa, e) catch return;
        if (!slot.found_existing) slot.value_ptr.* = .empty;

        slot.value_ptr.clearRetainingCapacity();
        slot.value_ptr.appendSlice(self.gpa, text) catch return;
        label.text = slot.value_ptr.items;
    }

    /// The node a path names, relative to the script's own.
    ///
    /// Same resolver the scene format uses for `path("...")`, so a path means
    /// the same thing in a script as it does in a file.
    fn nodeAt(ctx: ?*anyopaque, args: []const rg.Value) ?Entity {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return null));
        if (args.len < 1) return null;
        const path = rg.asStr(args[0]) orelse return null;
        return scene.path.resolve(context.world, context.entity, path) catch null;
    }

    fn selfNode(ctx: ?*anyopaque) ?Entity {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return null));
        return context.entity;
    }

    fn worldOf(ctx: ?*anyopaque) ?*World {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return null));
        return context.world;
    }

    /// True for the one frame a press and its release both landed on the
    /// button. A script polls this the way it polls a key, so a click is not
    /// missed by a frame and not seen twice.
    fn buttonFlag(world: *World, e: Entity, comptime field: []const u8) rg.Value {
        const button = world.get(ui.Button, e) orelse return rg.boolValue(false);
        return rg.boolValue(@field(button, field));
    }

    fn isPressed(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const world = worldOf(ctx) orelse return error.HostFailure;
        const e = selfNode(ctx) orelse return error.HostFailure;
        return buttonFlag(world, e, "clicked");
    }

    fn isPressedAt(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const world = worldOf(ctx) orelse return error.HostFailure;
        // A path that resolves to nothing reads as "not pressed" rather than
        // failing the script: a typo should not take the frame down, and a
        // node can legitimately be missing while a scene is being built.
        const e = nodeAt(ctx, args) orelse return rg.boolValue(false);
        return buttonFlag(world, e, "clicked");
    }

    fn isHovered(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const world = worldOf(ctx) orelse return error.HostFailure;
        const e = selfNode(ctx) orelse return error.HostFailure;
        return buttonFlag(world, e, "hovered");
    }

    fn isHoveredAt(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const world = worldOf(ctx) orelse return error.HostFailure;
        const e = nodeAt(ctx, args) orelse return rg.boolValue(false);
        return buttonFlag(world, e, "hovered");
    }

    fn setText(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return error.HostFailure));
        if (args.len != 1) return error.HostFailure;
        const text = rg.asStr(args[0]) orelse return error.HostFailure;
        context.system.writeText(context.entity, text);
        return rg.nilValue();
    }

    fn setTextAt(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return error.HostFailure));
        if (args.len != 2) return error.HostFailure;
        const text = rg.asStr(args[1]) orelse return error.HostFailure;
        const e = nodeAt(ctx, args) orelse return rg.nilValue();
        context.system.writeText(e, text);
        return rg.nilValue();
    }

    fn setVisibleFlag(world: *World, e: Entity, visible: bool) void {
        if (world.get(ui.Control, e)) |control| control.visible = visible;
    }

    fn setVisible(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const world = worldOf(ctx) orelse return error.HostFailure;
        const e = selfNode(ctx) orelse return error.HostFailure;
        if (args.len != 1) return error.HostFailure;
        setVisibleFlag(world, e, rg.asBool(args[0]) orelse return error.HostFailure);
        return rg.nilValue();
    }

    fn setVisibleAt(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        const world = worldOf(ctx) orelse return error.HostFailure;
        if (args.len != 2) return error.HostFailure;
        const e = nodeAt(ctx, args) orelse return rg.nilValue();
        setVisibleFlag(world, e, rg.asBool(args[1]) orelse return error.HostFailure);
        return rg.nilValue();
    }

    fn transformOf(ctx: ?*anyopaque) ?*Transform2D {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return null));
        return context.world.get(Transform2D, context.entity);
    }

    /// RoseGold widens int to float, so a script may hand back either. Accept
    /// both rather than making every call site write `1.0`.
    fn asNumber(v: rg.Value) ?f64 {
        return switch (rg.kindOf(v)) {
            .float => rg.asFloat(v),
            .int => @floatFromInt(rg.asInt(v).?),
            else => null,
        };
    }

    fn getX(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.position.x);
    }

    fn getY(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.position.y);
    }

    fn setPos(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 2) return error.HostFailure;
        const t = transformOf(ctx) orelse return error.HostFailure;
        const x = asNumber(args[0]) orelse return error.HostFailure;
        const y = asNumber(args[1]) orelse return error.HostFailure;
        t.position = .{ .x = @floatCast(x), .y = @floatCast(y) };
        return rg.nilValue();
    }

    fn getRotation(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.rotation);
    }

    fn setRotation(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 1) return error.HostFailure;
        const t = transformOf(ctx) orelse return error.HostFailure;
        const r = asNumber(args[0]) orelse return error.HostFailure;
        t.rotation = @floatCast(r);
        return rg.nilValue();
    }

    fn translate(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 2) return error.HostFailure;
        const t = transformOf(ctx) orelse return error.HostFailure;
        const dx = asNumber(args[0]) orelse return error.HostFailure;
        const dy = asNumber(args[1]) orelse return error.HostFailure;
        t.position.x += @floatCast(dx);
        t.position.y += @floatCast(dy);
        return rg.nilValue();
    }

    fn rotate(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 1) return error.HostFailure;
        const t = transformOf(ctx) orelse return error.HostFailure;
        const d = asNumber(args[0]) orelse return error.HostFailure;
        t.rotation += @floatCast(d);
        return rg.nilValue();
    }

    fn getScaleX(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.scale.x);
    }

    fn getScaleY(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.scale.y);
    }

    fn setScale(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 2) return error.HostFailure;
        const t = transformOf(ctx) orelse return error.HostFailure;
        const x = asNumber(args[0]) orelse return error.HostFailure;
        const y = asNumber(args[1]) orelse return error.HostFailure;
        t.scale = .{ .x = @floatCast(x), .y = @floatCast(y) };
        return rg.nilValue();
    }

    fn getWorldX(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.world.origin.x);
    }

    fn getWorldY(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const t = transformOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(t.world.origin.y);
    }

    fn getName(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const context: *Context = @ptrCast(@alignCast(ctx orelse return error.HostFailure));
        const name = context.world.get(Name, context.entity) orelse return error.HostFailure;
        // Borrowed: the scene arena owns it and outlives the Session.
        return rg.strValue(name.text);
    }

    fn rectOf(ctx: ?*anyopaque) ?*ColorRect {
        const context: *Context = @ptrCast(@alignCast(ctx orelse return null));
        return context.world.get(ColorRect, context.entity);
    }

    fn getSizeX(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const r = rectOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(r.size.x);
    }

    fn getSizeY(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const r = rectOf(ctx) orelse return error.HostFailure;
        return rg.floatValue(r.size.y);
    }

    fn setSize(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 2) return error.HostFailure;
        const r = rectOf(ctx) orelse return error.HostFailure;
        const w = asNumber(args[0]) orelse return error.HostFailure;
        const h = asNumber(args[1]) orelse return error.HostFailure;
        r.size = .{ .x = @floatCast(w), .y = @floatCast(h) };
        return rg.nilValue();
    }

    /// `set_color(r, g, b)` or `set_color(r, g, b, a)`, each 0..1.
    fn setColor(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        if (args.len != 3 and args.len != 4) return error.HostFailure;
        const rect = rectOf(ctx) orelse return error.HostFailure;

        var channels: [4]f32 = .{ 0, 0, 0, 1 };
        for (args, 0..) |arg, i| {
            channels[i] = @floatCast(asNumber(arg) orelse return error.HostFailure);
        }
        rect.color = .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] };
        return rg.nilValue();
    }

    /// `is_key_down("Left")`, using SDL's key names.
    ///
    /// Held state rather than this frame's presses, which is what a script
    /// asking "am I moving" wants.
    fn isKeyDown(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = ctx;
        if (args.len != 1) return error.HostFailure;
        const name = rg.asStr(args[0]) orelse return error.HostFailure;

        // SDL wants a sentinel-terminated name, and the script's string is not
        // one. Bounded on the stack: key names are short.
        var buffer: [32]u8 = undefined;
        if (name.len >= buffer.len) return rg.boolValue(false);
        @memcpy(buffer[0..name.len], name);
        buffer[name.len] = 0;

        return rg.boolValue(platform.isKeyDownNamed(buffer[0..name.len :0]));
    }

    /// Queues this node's destruction.
    ///
    /// Deferred, never immediate: the system is walking the script pool when
    /// this runs, and destroying an entity swap-pops that pool underneath the
    /// walk. The command buffer is exactly the mechanism for this.
    fn destroySelf(ctx: ?*anyopaque, args: []const rg.Value) rg.HostError!rg.Value {
        _ = args;
        const context: *Context = @ptrCast(@alignCast(ctx orelse return error.HostFailure));
        const commands = context.system.commands orelse return error.HostFailure;
        commands.destroy(context.entity) catch return error.OutOfMemory;
        return rg.nilValue();
    }
};

/// A `Sources` that reads from an in-memory table. Used by the editor and by
/// tests; the runtime supplies one backed by its mounted pack.
pub const MapSources = struct {
    entries: []const Entry,

    pub const Entry = struct { name: []const u8, source: []const u8 };

    pub fn sources(self: *const MapSources) Sources {
        return .{ .ctx = @constCast(self), .lookup = lookup };
    }

    fn lookup(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const MapSources = @ptrCast(@alignCast(ctx.?));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.source;
        }
        return null;
    }
};

const testing = std.testing;
const Hierarchy = scene.Hierarchy;

/// Collects reports so a test can assert on them, and so an expected failure
/// does not show up as a logged error.
const Collector = struct {
    count: usize = 0,
    errors: usize = 0,
    last: [512]u8 = undefined,
    last_len: usize = 0,

    fn reporter(self: *Collector) Reporter {
        return .{ .ctx = self, .report = take };
    }

    fn take(ctx: ?*anyopaque, level: Reporter.Level, text: []const u8) void {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        if (level == .err) self.errors += 1;
        const n = @min(text.len, self.last.len);
        @memcpy(self.last[0..n], text[0..n]);
        self.last_len = n;
    }

    fn message(self: *const Collector) []const u8 {
        return self.last[0..self.last_len];
    }
};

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

    fn node(self: *Fixture, source: []const u8) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform2D{});
        _ = try self.world.add(e, Script{ .source = source });
        return e;
    }
};

test "the component exists and stays serialisable without a VM" {
    // The component is engine data, so a scene carrying scripts round-trips
    // through a build with -Dscripting=false.
    const info = @typeInfo(Script).@"struct";
    try testing.expectEqual(@as(usize, 2), info.fields.len);
    try testing.expectEqualStrings("source", info.fields[0].name);
    try testing.expectEqualStrings("instance", Script.skip_fields[0]);
}

test "a script moves its own entity" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.node("mover.rg");

    const map: MapSources = .{ .entries = &.{.{
        .name = "mover.rg",
        .source =
        \\func _process(delta: float):
        \\    set_pos(get_x() + delta, get_y() + 2.0)
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(1.0);
    try testing.expectEqual(@as(usize, 0), system.failures());
    try testing.expectEqual(@as(f32, 1), f.world.get(Transform2D, e).?.position.x);
    try testing.expectEqual(@as(f32, 2), f.world.get(Transform2D, e).?.position.y);

    // State advances across frames rather than restarting.
    system.step(1.0);
    try testing.expectEqual(@as(f32, 2), f.world.get(Transform2D, e).?.position.x);
    try testing.expectEqual(@as(f32, 4), f.world.get(Transform2D, e).?.position.y);
}

test "each entity gets its own script state" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const a = try f.node("counter.rg");
    const b = try f.node("counter.rg");
    // b starts somewhere else, so the two cannot be confused.
    f.world.get(Transform2D, b).?.position = .{ .x = 100, .y = 0 };

    const map: MapSources = .{ .entries = &.{.{
        .name = "counter.rg",
        .source =
        \\var ticks: float = 0.0
        \\
        \\func _process(delta: float):
        \\    ticks = ticks + 1.0
        \\    set_pos(get_x() + ticks, get_y())
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    system.step(0.0);
    try testing.expectEqual(@as(usize, 0), system.failures());

    // Both advanced by 1 then 2 from their own starting points. Shared globals
    // would have given the second instance a different count.
    try testing.expectEqual(@as(f32, 3), f.world.get(Transform2D, a).?.position.x);
    try testing.expectEqual(@as(f32, 103), f.world.get(Transform2D, b).?.position.x);
}

test "a script cannot reach another entity" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const scripted = try f.node("mover.rg");
    const bystander = try f.world.create();
    try f.tree.addRoot(&f.world, bystander);
    _ = try f.world.add(bystander, Transform2D{ .position = .{ .x = 7, .y = 7 } });

    const map: MapSources = .{ .entries = &.{.{
        .name = "mover.rg",
        .source = "func _process(delta: float):\n    set_pos(1.0, 1.0)\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();
    system.step(0.016);

    try testing.expectEqual(@as(f32, 1), f.world.get(Transform2D, scripted).?.position.x);
    // The host context is bound to one entity, so there is no reachable way to
    // touch this one.
    try testing.expectEqual(@as(f32, 7), f.world.get(Transform2D, bystander).?.position.x);
}

test "a broken script is switched off, not retried forever" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    _ = try f.node("bad.rg");
    const map: MapSources = .{ .entries = &.{.{
        .name = "bad.rg",
        .source = "func _process(delta: float):\n    ((( not valid\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());

    // Still 1 after more frames: the failure was recorded once, not per frame.
    system.step(0.0);
    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());
}

test "a missing script source is reported once" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    _ = try f.node("nowhere.rg");
    const map: MapSources = .{ .entries = &.{} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());
}

test "an entity with no transform does not take the system down" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    // A script whose host calls cannot work, because there is nothing to move.
    const e = try f.world.create();
    _ = try f.world.add(e, Script{ .source = "mover.rg" });

    const map: MapSources = .{ .entries = &.{.{
        .name = "mover.rg",
        .source = "func _process(delta: float):\n    set_pos(1.0, 1.0)\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    // The host function fails, the script faults, and it is switched off —
    // rather than dereferencing a component that is not there.
    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());
}

test "the transform surface covers scale, rotation and relative moves" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();
    const e = try f.node("all.rg");

    const map: MapSources = .{ .entries = &.{.{
        .name = "all.rg",
        .source =
        \\func _process(delta: float):
        \\    translate(5.0, 3.0)
        \\    rotate(0.5)
        \\    set_scale(2.0, 4.0)
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    system.step(0.0);
    try testing.expectEqual(@as(usize, 0), system.failures());

    const t = f.world.get(Transform2D, e).?;
    // translate and rotate accumulate; set_scale is absolute.
    try testing.expectEqual(@as(f32, 10), t.position.x);
    try testing.expectEqual(@as(f32, 6), t.position.y);
    try testing.expectApproxEqAbs(@as(f32, 1), t.rotation, 1e-6);
    try testing.expectEqual(@as(f32, 2), t.scale.x);
    try testing.expectEqual(@as(f32, 4), t.scale.y);
}

test "a script reads its own name and edits its own appearance" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.node("look.rg");
    _ = try f.world.add(e, Name{ .text = "Crate" });
    _ = try f.world.add(e, render.ColorRect{ .size = .{ .x = 10, .y = 20 } });

    const map: MapSources = .{ .entries = &.{.{
        .name = "look.rg",
        .source =
        \\var seen: str = ""
        \\
        \\func _process(delta: float):
        \\    seen = get_name()
        \\    print("name is", seen)
        \\    set_size(get_size_x() * 2.0, get_size_y())
        \\    set_color(1.0, 0.0, 0.0, 0.5)
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    try testing.expectEqual(@as(usize, 0), system.failures());

    const rect = f.world.get(render.ColorRect, e).?;
    try testing.expectEqual(@as(f32, 20), rect.size.x);
    try testing.expectEqual(@as(f32, 20), rect.size.y);
    try testing.expectEqual(@as(f32, 1), rect.color.r);
    try testing.expectEqual(@as(f32, 0.5), rect.color.a);

    // print goes to the reporter, which is where script errors go too.
    try testing.expect(collector.count > 0);
    try testing.expect(std.mem.indexOf(u8, collector.message(), "Crate") != null);
}

test "destroy_self is deferred to the command buffer" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const doomed = try f.node("bye.rg");
    const survivor = try f.node("");

    var commands: scene.CommandBuffer = .init(gpa);
    defer commands.deinit();

    const map: MapSources = .{ .entries = &.{.{
        .name = "bye.rg",
        .source = "func _process(delta: float):\n    destroy_self()\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
        .commands = &commands,
    });
    defer system.deinit();

    system.step(0.0);
    // Still alive: destroying mid-walk would swap-pop the pool the system is
    // iterating.
    try testing.expect(f.world.isAlive(doomed));

    try commands.flush(&f.world, &f.tree);
    try testing.expect(!f.world.isAlive(doomed));
    try testing.expect(f.world.isAlive(survivor));

    // And the next step drops the orphaned Session rather than calling into it
    // with a dead entity.
    system.step(0.0);
    try testing.expectEqual(@as(usize, 0), system.failures());
}

test "destroy_self without a command buffer fails instead of corrupting" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();
    const e = try f.node("bye.rg");

    const map: MapSources = .{ .entries = &.{.{
        .name = "bye.rg",
        .source = "func _process(delta: float):\n    destroy_self()\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());
    try testing.expect(f.world.isAlive(e));
}

test "is_key_down answers without a window rather than crashing" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();
    const e = try f.node("keys.rg");

    const map: MapSources = .{ .entries = &.{.{
        .name = "keys.rg",
        .source =
        \\func _process(delta: float):
        \\    if is_key_down("Left"):
        \\        translate(-1.0, 0.0)
        \\    if is_key_down("NotARealKey"):
        \\        translate(0.0, 99.0)
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    // No SDL video here, so nothing is held and an unknown name is simply
    // false — neither is an error.
    system.step(0.0);
    try testing.expectEqual(@as(usize, 0), system.failures());
    try testing.expectEqual(@as(f32, 0), f.world.get(Transform2D, e).?.position.y);
}

test "a host call against a missing component fails the script, not the engine" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();
    // Has a Transform2D but no ColorRect.
    _ = try f.node("paint.rg");

    const map: MapSources = .{ .entries = &.{.{
        .name = "paint.rg",
        .source = "func _process(delta: float):\n    set_color(1.0, 0.0, 0.0)\n",
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.0);
    try testing.expectEqual(@as(usize, 1), system.failures());
    try testing.expect(collector.count > 0);
}

test "a scene with no scripts is free" {
    const gpa = testing.allocator;
    var f: Fixture = .init(gpa);
    defer f.deinit();

    const map: MapSources = .{ .entries = &.{} };
    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(0.016);
    try testing.expectEqual(@as(usize, 0), system.failures());
}

test "a script reads a button and writes a label" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const panel = try f.node("menu.rg");
    _ = try f.world.add(panel, render.Label{ .text = "idle" });

    // A button on the same node, so the plain form has something to read.
    _ = try f.world.add(panel, ui.Button{ .clicked = true, .hovered = true });

    const map: MapSources = .{ .entries = &.{.{
        .name = "menu.rg",
        .source =
        \\func _process(delta: float):
        \\    if is_pressed():
        \\        set_text("clicked")
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(1.0);
    try testing.expectEqual(@as(usize, 0), system.failures());
    try testing.expectEqualStrings("clicked", f.world.get(render.Label, panel).?.text);
}

test "setting text every frame reuses one buffer" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.node("ticker.rg");
    _ = try f.world.add(e, render.Label{});

    const map: MapSources = .{ .entries = &.{.{
        .name = "ticker.rg",
        .source =
        \\var n: float = 0.0
        \\func _process(delta: float):
        \\    n = n + 1.0
        \\    set_text("frame")
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    // A score updated every frame is the normal case, so the buffer has to be
    // reused rather than appended to. An arena here would leak a string a
    // frame, which the allocator in these tests would catch only at teardown.
    for (0..200) |_| system.step(1.0 / 60.0);

    try testing.expectEqual(@as(usize, 1), system.texts.count());
    try testing.expectEqualStrings("frame", f.world.get(render.Label, e).?.text);
}

test "a path that names nothing reads as not pressed" {
    if (!scripting.available) return error.SkipZigTest;
    const gpa = testing.allocator;

    var f: Fixture = .init(gpa);
    defer f.deinit();

    const e = try f.node("typo.rg");
    _ = try f.world.add(e, render.Label{ .text = "before" });

    const map: MapSources = .{ .entries = &.{.{
        .name = "typo.rg",
        .source =
        \\func _process(delta: float):
        \\    if is_pressed_at("Nowhere/At/All"):
        \\        set_text("should not happen")
        ,
    }} };

    var collector: Collector = .{};
    var system: System = .init(gpa, &f.world, .{
        .sources = map.sources(),
        .reporter = collector.reporter(),
    });
    defer system.deinit();

    system.step(1.0);
    // Quiet rather than a fault: a mistyped path in a menu should not switch
    // the script off, and a node can legitimately be missing mid-build.
    try testing.expectEqual(@as(usize, 0), system.failures());
    try testing.expectEqualStrings("before", f.world.get(render.Label, e).?.text);
}
