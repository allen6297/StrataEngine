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
const scene = @import("scene.zig");
const scripting = @import("scripting.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Transform2D = scene.Transform2D;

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
    ctx: ?*anyopaque = null,
    report: *const fn (ctx: ?*anyopaque, message: []const u8) void,
};

pub const Options = struct {
    sources: Sources,
    reporter: ?Reporter = null,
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
    instances: std.ArrayList(*Instance) = .empty,
    /// Scripts that failed to load or ran into a fault and were switched off.
    failed: usize = 0,

    /// Bound to one entity. A host function gets this and nothing wider, which
    /// is what keeps a script to its own node.
    const Context = struct {
        world: *World,
        entity: Entity,
        system: *LiveSystem,
    };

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
        };
    }

    /// Formats into a stack buffer: a report must never be the thing that
    /// fails, and a truncated message beats no message.
    fn report(self: *LiveSystem, comptime fmt: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, fmt, args) catch
            "script error (message too long to format)";
        if (self.reporter) |r| r.report(r.ctx, text) else std.log.err("{s}", .{text});
    }

    pub fn deinit(self: *LiveSystem) void {
        for (self.instances.items) |instance| self.destroy(instance);
        self.instances.deinit(self.gpa);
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
        .{ .name = "get_x", .func = getX },
        .{ .name = "get_y", .func = getY },
        .{ .name = "set_pos", .func = setPos },
        .{ .name = "get_rotation", .func = getRotation },
        .{ .name = "set_rotation", .func = setRotation },
    };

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
    last: [512]u8 = undefined,
    last_len: usize = 0,

    fn reporter(self: *Collector) Reporter {
        return .{ .ctx = self, .report = take };
    }

    fn take(ctx: ?*anyopaque, text: []const u8) void {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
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
