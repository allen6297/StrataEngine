//! Reflection over component types: read and write fields by name at runtime.
//!
//! This is the keystone the scene format, the inspector, and the scripting
//! marshalling boundary all sit on. Comptime walks each registered component's
//! fields once and emits a runtime table; everything downstream works in terms
//! of `"transform2d"` and `"position"` rather than Zig types.
//!
//! A component opts a field out of serialisation with a `skip_fields`
//! declaration. Derived state needs this — `Transform2D.world` is recomputed
//! by propagation every frame, so writing it into a scene file would be noise
//! that changes on every save.
//!
//!     pub const Transform2D = struct {
//!         pub const skip_fields = .{"world"};
//!         ...
//!     };
//!
//! The name a component answers to in a file defaults to its type name
//! lower-cased (`Transform2D` -> `transform2d`) and can be overridden with a
//! `component_name` declaration.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ecs = @import("../ecs.zig");
const math = @import("../math.zig");
const assets = @import("../assets.zig");
const value_mod = @import("value.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Value = value_mod.Value;

pub const FieldKind = enum {
    bool,
    int,
    uint,
    float,
    string,
    vec2,
    vec3,
    quat,
    color,
    asset,
    /// Written as `path("../Player")` and resolved to a handle after load.
    entity,
    /// A fixed set of named choices, written as the variant name. A name
    /// rather than an ordinal so reordering the Zig enum cannot silently
    /// change what an existing scene file means.
    enumeration,

    /// Entity fields cannot travel as a `Value` — a handle means nothing in a
    /// file — so they use the dedicated entity accessors instead.
    pub fn isReference(kind: FieldKind) bool {
        return kind == .entity;
    }
};

pub const FieldInfo = struct {
    name: []const u8,
    kind: FieldKind,
    /// Every variant name, in declaration order. Empty unless `kind` is
    /// `.enumeration`. The inspector needs the whole set to offer a choice,
    /// and it is known at comptime, so there is no reason to make it ask.
    choices: []const []const u8 = &.{},
};

pub const SnapshotError = error{MissingComponent} || Allocator.Error;

pub const FieldError = error{
    MissingComponent,
    UnknownField,
    /// The value's shape doesn't fit the field, e.g. `(1, 2)` into an f32.
    TypeMismatch,
    /// Right shape, unrepresentable magnitude — an out-of-range integer.
    OutOfRange,
};

pub const ComponentInfo = struct {
    /// What this component is called in a scene file.
    name: []const u8,
    /// The Zig type name, for diagnostics.
    type_name: []const u8,
    fields: []const FieldInfo,

    addDefault: *const fn (*World, Entity) Allocator.Error!void,
    has: *const fn (*const World, Entity) bool,
    setField: *const fn (*World, Entity, usize, Value) FieldError!void,
    getField: *const fn (*const World, Entity, usize) FieldError!Value,
    setEntityField: *const fn (*World, Entity, usize, Entity) FieldError!void,
    getEntityField: *const fn (*const World, Entity, usize) FieldError!Entity,
    /// Whether the field still holds the value a freshly-added component would
    /// have. The saver skips those, so a scene file records only what was
    /// actually authored and diffs stay small.
    isDefault: *const fn (*const World, Entity, usize) FieldError!bool,

    remove: *const fn (*World, Entity) bool,
    /// Copies the whole component into `a`. Undoing a component removal needs
    /// the entire value back, not field by field — a field walk would lose
    /// anything the registry cannot express, and skipped fields are exactly
    /// the ones it cannot.
    snapshot: *const fn (*const World, Entity, Allocator) SnapshotError!*const anyopaque,
    /// Writes a snapshot back. The pointer must have come from `snapshot` on
    /// this same component.
    restore: *const fn (*World, Entity, *const anyopaque) Allocator.Error!void,

    pub fn fieldIndex(self: *const ComponentInfo, name: []const u8) ?usize {
        for (self.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) return i;
        }
        return null;
    }

    pub fn field(self: *const ComponentInfo, name: []const u8) ?*const FieldInfo {
        const i = self.fieldIndex(name) orelse return null;
        return &self.fields[i];
    }
};

/// A named component bundle. Node types are templates applied at creation, not
/// classes — a node may carry components beyond its type's bundle, which is
/// why the type name is stored in the file rather than derived from the
/// component set.
pub const NodeType = struct {
    name: []const u8,
    components: []const []const u8,
};

pub const Registry = struct {
    components: []const ComponentInfo,
    node_types: []const NodeType,

    pub fn init(comptime component_types: anytype, comptime node_types: []const NodeType) Registry {
        const components = comptime buildComponents(component_types);
        comptime validateNodeTypes(components, node_types);
        return .{ .components = components, .node_types = node_types };
    }

    pub fn component(self: Registry, name: []const u8) ?*const ComponentInfo {
        for (self.components) |*info| {
            if (std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }

    pub fn nodeType(self: Registry, name: []const u8) ?*const NodeType {
        for (self.node_types) |*nt| {
            if (std.mem.eql(u8, nt.name, name)) return nt;
        }
        return null;
    }
};

fn buildComponents(comptime types: anytype) []const ComponentInfo {
    comptime {
        // Grows with the product of registered components; the default quota
        // is a runaway-loop guard, not a budget.
        @setEvalBranchQuota(50_000);
        var out: []const ComponentInfo = &.{};
        for (types) |T| out = out ++ [_]ComponentInfo{infoFor(T)};

        // Two components answering to the same name would make property lines
        // ambiguous, and the failure would only surface as a mis-loaded scene.
        for (out, 0..) |a, i| {
            for (out[i + 1 ..]) |b| {
                if (std.mem.eql(u8, a.name, b.name)) {
                    @compileError("two components share the file name '" ++ a.name ++
                        "': " ++ a.type_name ++ " and " ++ b.type_name);
                }
            }
        }
        return out;
    }
}

fn validateNodeTypes(comptime components: []const ComponentInfo, comptime node_types: []const NodeType) void {
    comptime {
        // Every node type checks every component name against every registered
        // component, so the work grows with the product of the two. The default
        // quota is a loop guard, not a budget, and this loop is bounded by the
        // registry's own size.
        @setEvalBranchQuota(20_000);
        for (node_types) |nt| {
            for (nt.components) |wanted| {
                var found = false;
                for (components) |info| {
                    if (std.mem.eql(u8, info.name, wanted)) found = true;
                }
                if (!found) {
                    @compileError("node type '" ++ nt.name ++ "' wants unregistered component '" ++ wanted ++ "'");
                }
            }
        }
    }
}

fn infoFor(comptime T: type) ComponentInfo {
    comptime requireDefaults(T);
    const fields = comptime serializableFields(T);
    const impl = Impl(T);
    return .{
        .name = comptime componentName(T),
        .type_name = @typeName(T),
        .fields = fields,
        .addDefault = impl.addDefault,
        .has = impl.has,
        .setField = impl.setField,
        .getField = impl.getField,
        .setEntityField = impl.setEntityField,
        .getEntityField = impl.getEntityField,
        .isDefault = impl.isDefault,
        .remove = impl.remove,
        .snapshot = impl.snapshot,
        .restore = impl.restore,
    };
}

/// Every registered component must be default-constructible: the loader adds
/// one before applying properties, and the saver compares against those
/// defaults to decide what is worth writing.
fn requireDefaults(comptime T: type) void {
    for (@typeInfo(T).@"struct".fields) |f| {
        if (f.default_value_ptr == null) {
            @compileError(@typeName(T) ++ "." ++ f.name ++ " has no default value. " ++
                "Registered components must be constructible as " ++ @typeName(T) ++ "{}.");
        }
    }
}

fn componentName(comptime T: type) []const u8 {
    if (@hasDecl(T, "component_name")) return T.component_name;
    comptime {
        const full = @typeName(T);
        const start = if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| i + 1 else 0;
        var buf: [full.len - start]u8 = undefined;
        for (full[start..], 0..) |c, i| buf[i] = std.ascii.toLower(c);
        const out = buf;
        return &out;
    }
}

fn skipped(comptime T: type, comptime name: []const u8) bool {
    if (!@hasDecl(T, "skip_fields")) return false;
    inline for (T.skip_fields) |s| {
        if (std.mem.eql(u8, s, name)) return true;
    }
    return false;
}

fn serializableFields(comptime T: type) []const FieldInfo {
    comptime {
        var out: []const FieldInfo = &.{};
        for (@typeInfo(T).@"struct".fields) |f| {
            if (skipped(T, f.name)) continue;
            out = out ++ [_]FieldInfo{.{
                .name = f.name,
                .kind = kindOf(T, f.name, f.type),
                .choices = choicesOf(f.type),
            }};
        }
        return out;
    }
}

fn kindOf(comptime T: type, comptime field_name: []const u8, comptime F: type) FieldKind {
    if (F == math.Vec2) return .vec2;
    if (F == math.Vec3) return .vec3;
    if (F == math.Quat) return .quat;
    if (F == math.Color) return .color;
    if (F == assets.AssetId) return .asset;
    if (F == Entity) return .entity;
    if (F == []const u8) return .string;
    return switch (@typeInfo(F)) {
        .bool => .bool,
        .@"enum" => .enumeration,
        .int => |i| if (i.signedness == .signed) .int else .uint,
        .float => .float,
        else => @compileError(@typeName(T) ++ "." ++ field_name ++ " has type " ++
            @typeName(F) ++ ", which cannot be serialised. Add \"" ++ field_name ++
            "\" to " ++ @typeName(T) ++ ".skip_fields, or give it a supported type."),
    };
}

/// The variant names of an enum field, or nothing for any other type.
fn choicesOf(comptime F: type) []const []const u8 {
    return switch (@typeInfo(F)) {
        .@"enum" => |e| comptime blk: {
            var names: []const []const u8 = &.{};
            for (e.fields) |f| names = names ++ [_][]const u8{f.name};
            break :blk names;
        },
        else => &.{},
    };
}

fn Impl(comptime T: type) type {
    const fields = serializableFields(T);

    return struct {
        fn addDefault(world: *World, e: Entity) Allocator.Error!void {
            if (world.has(T, e)) return;
            _ = try world.add(e, T{});
        }

        fn has(world: *const World, e: Entity) bool {
            return world.has(T, e);
        }

        fn setField(world: *World, e: Entity, index: usize, v: Value) FieldError!void {
            const component = world.get(T, e) orelse return error.MissingComponent;
            inline for (fields, 0..) |f, i| {
                if (i == index) {
                    if (comptime f.kind.isReference()) return error.TypeMismatch;
                    return writeField(@FieldType(T, f.name), &@field(component, f.name), v);
                }
            }
            return error.UnknownField;
        }

        fn getField(world: *const World, e: Entity, index: usize) FieldError!Value {
            const component = world.get(T, e) orelse return error.MissingComponent;
            inline for (fields, 0..) |f, i| {
                if (i == index) {
                    if (comptime f.kind.isReference()) return error.TypeMismatch;
                    return readField(@FieldType(T, f.name), @field(component, f.name));
                }
            }
            return error.UnknownField;
        }

        fn setEntityField(world: *World, e: Entity, index: usize, target: Entity) FieldError!void {
            const component = world.get(T, e) orelse return error.MissingComponent;
            inline for (fields, 0..) |f, i| {
                if (i == index) {
                    if (comptime !f.kind.isReference()) return error.TypeMismatch;
                    @field(component, f.name) = target;
                    return;
                }
            }
            return error.UnknownField;
        }

        fn getEntityField(world: *const World, e: Entity, index: usize) FieldError!Entity {
            const component = world.get(T, e) orelse return error.MissingComponent;
            inline for (fields, 0..) |f, i| {
                if (i == index) {
                    if (comptime !f.kind.isReference()) return error.TypeMismatch;
                    return @field(component, f.name);
                }
            }
            return error.UnknownField;
        }

        fn remove(world: *World, e: Entity) bool {
            return world.remove(T, e);
        }

        fn snapshot(world: *const World, e: Entity, a: Allocator) SnapshotError!*const anyopaque {
            const component = world.get(T, e) orelse return error.MissingComponent;
            const copy = try a.create(T);
            copy.* = component.*;
            return copy;
        }

        fn restore(world: *World, e: Entity, ptr: *const anyopaque) Allocator.Error!void {
            const typed: *const T = @ptrCast(@alignCast(ptr));
            _ = try world.add(e, typed.*);
        }

        fn isDefault(world: *const World, e: Entity, index: usize) FieldError!bool {
            const component = world.get(T, e) orelse return error.MissingComponent;
            const fresh: T = .{};
            inline for (fields, 0..) |f, i| {
                if (i == index) {
                    const F = @FieldType(T, f.name);
                    const current = @field(component, f.name);
                    const initial = @field(fresh, f.name);
                    if (F == []const u8) return std.mem.eql(u8, current, initial);
                    return std.meta.eql(current, initial);
                }
            }
            return error.UnknownField;
        }
    };
}

fn numeric(v: Value) FieldError!f64 {
    return switch (v) {
        .float => |f| f,
        .int => |i| @floatFromInt(i),
        else => error.TypeMismatch,
    };
}

fn tupleOf(v: Value, comptime n: usize) FieldError![n]f64 {
    const t = switch (v) {
        .tuple => |t| t,
        else => return error.TypeMismatch,
    };
    if (t.len != n) return error.TypeMismatch;
    var out: [n]f64 = undefined;
    @memcpy(&out, t.items[0..n]);
    return out;
}

fn writeField(comptime F: type, dst: *F, v: Value) FieldError!void {
    if (F == math.Vec2) {
        const t = try tupleOf(v, 2);
        dst.* = .{ .x = @floatCast(t[0]), .y = @floatCast(t[1]) };
        return;
    }
    if (F == math.Vec3) {
        const t = try tupleOf(v, 3);
        dst.* = .{ .x = @floatCast(t[0]), .y = @floatCast(t[1]), .z = @floatCast(t[2]) };
        return;
    }
    if (F == math.Quat) {
        const t = try tupleOf(v, 4);
        dst.* = .{
            .x = @floatCast(t[0]),
            .y = @floatCast(t[1]),
            .z = @floatCast(t[2]),
            .w = @floatCast(t[3]),
        };
        return;
    }
    if (F == math.Color) {
        const t = try tupleOf(v, 4);
        dst.* = .{
            .r = @floatCast(t[0]),
            .g = @floatCast(t[1]),
            .b = @floatCast(t[2]),
            .a = @floatCast(t[3]),
        };
        return;
    }
    if (F == assets.AssetId) {
        dst.* = switch (v) {
            .asset => |id| id,
            else => return error.TypeMismatch,
        };
        return;
    }
    if (F == []const u8) {
        dst.* = switch (v) {
            .string => |s| s,
            else => return error.TypeMismatch,
        };
        return;
    }

    switch (@typeInfo(F)) {
        .bool => dst.* = switch (v) {
            .bool => |b| b,
            else => return error.TypeMismatch,
        },
        // An unknown name is a mismatch rather than a silent fallback to the
        // first variant: a scene naming a choice this build does not have is
        // something the loader should report, not quietly reinterpret.
        .@"enum" => dst.* = switch (v) {
            .string => |name| std.meta.stringToEnum(F, name) orelse return error.TypeMismatch,
            else => return error.TypeMismatch,
        },
        .float => dst.* = @floatCast(try numeric(v)),
        .int => {
            const raw = switch (v) {
                .int => |i| i,
                else => return error.TypeMismatch,
            };
            if (raw < std.math.minInt(F) or raw > std.math.maxInt(F)) return error.OutOfRange;
            dst.* = @intCast(raw);
        },
        else => comptime unreachable,
    }
}

fn readField(comptime F: type, src: F) FieldError!Value {
    if (F == math.Vec2) return .tuple2(src.x, src.y);
    if (F == math.Vec3) return .tuple3(src.x, src.y, src.z);
    if (F == math.Quat) return .tuple4(src.x, src.y, src.z, src.w);
    if (F == math.Color) return .tuple4(src.r, src.g, src.b, src.a);
    if (F == assets.AssetId) return .{ .asset = src };
    if (F == []const u8) return .{ .string = src };

    return switch (@typeInfo(F)) {
        .bool => .{ .bool = src },
        .@"enum" => .{ .string = @tagName(src) },
        .float => .{ .float = @floatCast(src) },
        .int => .{ .int = @intCast(src) },
        else => comptime unreachable,
    };
}

const testing = std.testing;

const Sprite = struct {
    texture: assets.AssetId = .none,
    frame: u16 = 0,
    visible: bool = true,
    tint: math.Vec3 = .one,
};

const Body = struct {
    pub const component_name = "rigidbody";
    pub const skip_fields = .{"cached_mass"};

    pub const Mode = enum { static, dynamic };

    mass: f32 = 1,
    layers: u8 = 1,
    mode: Mode = .dynamic,
    cached_mass: f64 = 0,
};

const Follow = struct {
    target: Entity = .none,
    offset: math.Vec2 = .{},
};

const Label = struct {
    text: []const u8 = "",
};

const Pose = struct {
    pub const skip_fields = .{"world"};
    position: math.Vec3 = .{},
    rotation: math.Quat = .identity,
    world: math.Affine3D = .identity,
};

const test_registry: Registry = .init(
    .{ Sprite, Body, Follow, Label, Pose },
    &.{
        .{ .name = "Node", .components = &.{} },
        .{ .name = "Sprite2D", .components = &.{"sprite"} },
        .{ .name = "Prop", .components = &.{ "sprite", "rigidbody" } },
    },
);

test "component names default to the lower-cased type name" {
    try testing.expect(test_registry.component("sprite") != null);
    try testing.expect(test_registry.component("follow") != null);
    try testing.expect(test_registry.component("Sprite") == null);
}

test "component_name overrides the default" {
    try testing.expect(test_registry.component("rigidbody") != null);
    try testing.expect(test_registry.component("body") == null);
}

test "skip_fields keeps derived state out of the field table" {
    const body = test_registry.component("rigidbody").?;
    try testing.expectEqual(@as(usize, 3), body.fields.len);
    try testing.expect(body.field("mass") != null);
    try testing.expect(body.field("cached_mass") == null);

    // Pose.world is an Affine3D, which has no field kind at all — it compiles
    // only because skip_fields excludes it before kindOf ever sees it.
    const pose = test_registry.component("pose").?;
    try testing.expectEqual(@as(usize, 2), pose.fields.len);
}

test "field kinds follow the Zig types" {
    const sprite = test_registry.component("sprite").?;
    try testing.expectEqual(FieldKind.asset, sprite.field("texture").?.kind);
    try testing.expectEqual(FieldKind.uint, sprite.field("frame").?.kind);
    try testing.expectEqual(FieldKind.bool, sprite.field("visible").?.kind);
    try testing.expectEqual(FieldKind.vec3, sprite.field("tint").?.kind);

    const body = test_registry.component("rigidbody").?;
    try testing.expectEqual(FieldKind.float, body.field("mass").?.kind);

    const follow = test_registry.component("follow").?;
    try testing.expectEqual(FieldKind.entity, follow.field("target").?.kind);
    try testing.expectEqual(FieldKind.vec2, follow.field("offset").?.kind);

    try testing.expectEqual(FieldKind.string, test_registry.component("label").?.field("text").?.kind);
    try testing.expectEqual(FieldKind.quat, test_registry.component("pose").?.field("rotation").?.kind);
}

test "fields round-trip through set and get" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const sprite = test_registry.component("sprite").?;
    try sprite.addDefault(&world, e);
    try testing.expect(sprite.has(&world, e));

    const id = try assets.AssetId.parse("a3f9e2c1");
    try sprite.setField(&world, e, sprite.fieldIndex("texture").?, .{ .asset = id });
    try sprite.setField(&world, e, sprite.fieldIndex("frame").?, .{ .int = 7 });
    try sprite.setField(&world, e, sprite.fieldIndex("visible").?, .{ .bool = false });
    try sprite.setField(&world, e, sprite.fieldIndex("tint").?, .tuple3(0.5, 0.25, 1));

    const stored = world.get(Sprite, e).?;
    try testing.expectEqual(id, stored.texture);
    try testing.expectEqual(@as(u16, 7), stored.frame);
    try testing.expectEqual(false, stored.visible);
    try testing.expectEqual(@as(f32, 0.5), stored.tint.x);

    try testing.expectEqual(id, (try sprite.getField(&world, e, 0)).asset);
    try testing.expectEqual(@as(i64, 7), (try sprite.getField(&world, e, 1)).int);
    try testing.expectEqual(false, (try sprite.getField(&world, e, 2)).bool);
    try testing.expectEqualSlices(
        f64,
        &.{ 0.5, 0.25, 1 },
        (try sprite.getField(&world, e, 3)).tuple.slice(),
    );
}

test "an int value fills a float field but not the reverse" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const body = test_registry.component("rigidbody").?;
    try body.addDefault(&world, e);

    try body.setField(&world, e, body.fieldIndex("mass").?, .{ .int = 5 });
    try testing.expectEqual(@as(f32, 5), world.get(Body, e).?.mass);

    try body.setField(&world, e, body.fieldIndex("mass").?, .{ .float = 2.5 });
    try testing.expectEqual(@as(f32, 2.5), world.get(Body, e).?.mass);

    try testing.expectError(
        error.TypeMismatch,
        body.setField(&world, e, body.fieldIndex("layers").?, .{ .float = 2.5 }),
    );
}

test "mismatched shapes and magnitudes are rejected" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const sprite = test_registry.component("sprite").?;
    try sprite.addDefault(&world, e);

    const tint = sprite.fieldIndex("tint").?;
    const frame = sprite.fieldIndex("frame").?;

    // Right kind, wrong arity.
    try testing.expectError(error.TypeMismatch, sprite.setField(&world, e, tint, .tuple2(1, 2)));
    try testing.expectError(error.TypeMismatch, sprite.setField(&world, e, tint, .tuple4(1, 2, 3, 4)));
    // Wrong kind entirely.
    try testing.expectError(error.TypeMismatch, sprite.setField(&world, e, tint, .{ .bool = true }));
    try testing.expectError(error.TypeMismatch, sprite.setField(&world, e, frame, .{ .string = "x" }));
    // Right kind, out of range for a u16.
    try testing.expectError(error.OutOfRange, sprite.setField(&world, e, frame, .{ .int = 70000 }));
    try testing.expectError(error.OutOfRange, sprite.setField(&world, e, frame, .{ .int = -1 }));
}

test "missing components and unknown fields are reported" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const sprite = test_registry.component("sprite").?;

    try testing.expect(!sprite.has(&world, e));
    try testing.expectError(error.MissingComponent, sprite.setField(&world, e, 0, .{ .int = 1 }));
    try testing.expectError(error.MissingComponent, sprite.getField(&world, e, 0));

    try sprite.addDefault(&world, e);
    try testing.expectError(error.UnknownField, sprite.setField(&world, e, 99, .{ .int = 1 }));
    try testing.expect(sprite.fieldIndex("nope") == null);
}

test "addDefault leaves an existing component alone" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const sprite = test_registry.component("sprite").?;
    try sprite.addDefault(&world, e);
    try sprite.setField(&world, e, sprite.fieldIndex("frame").?, .{ .int = 3 });

    try sprite.addDefault(&world, e);
    try testing.expectEqual(@as(u16, 3), world.get(Sprite, e).?.frame);
}

test "entity fields use the reference accessors, not values" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const target = try world.create();
    const follow = test_registry.component("follow").?;
    try follow.addDefault(&world, e);

    const target_field = follow.fieldIndex("target").?;
    const offset_field = follow.fieldIndex("offset").?;

    // A handle has no meaning in a file, so it cannot travel as a Value.
    try testing.expectError(
        error.TypeMismatch,
        follow.setField(&world, e, target_field, .{ .path = "../Player" }),
    );
    try testing.expectError(error.TypeMismatch, follow.getField(&world, e, target_field));

    try follow.setEntityField(&world, e, target_field, target);
    try testing.expectEqual(target, world.get(Follow, e).?.target);
    try testing.expectEqual(target, try follow.getEntityField(&world, e, target_field));

    // And the reverse: a non-reference field rejects the entity accessors.
    try testing.expectError(
        error.TypeMismatch,
        follow.setEntityField(&world, e, offset_field, target),
    );
    try testing.expectError(error.TypeMismatch, follow.getEntityField(&world, e, offset_field));
}

test "string fields borrow, they do not copy" {
    var world: World = .init(testing.allocator);
    defer world.deinit();

    const e = try world.create();
    const label = test_registry.component("label").?;
    try label.addDefault(&world, e);

    const source = "hello";
    try label.setField(&world, e, 0, .{ .string = source });
    try testing.expectEqual(source.ptr, world.get(Label, e).?.text.ptr);
    try testing.expectEqualStrings("hello", (try label.getField(&world, e, 0)).string);
}

test "node types name their bundles" {
    try testing.expectEqual(@as(usize, 0), test_registry.nodeType("Node").?.components.len);
    try testing.expectEqualStrings("sprite", test_registry.nodeType("Sprite2D").?.components[0]);
    try testing.expectEqual(@as(usize, 2), test_registry.nodeType("Prop").?.components.len);
    try testing.expect(test_registry.nodeType("Missing") == null);
}

test "an enum field round-trips through its variant name" {
    var world: World = .init(testing.allocator);
    defer world.deinit();
    const e = try world.create();

    const body = test_registry.component("rigidbody").?;
    try body.addDefault(&world, e);
    const mode = body.fieldIndex("mode").?;

    try testing.expectEqual(FieldKind.enumeration, body.fields[mode].kind);
    try testing.expectEqualStrings("dynamic", (try body.getField(&world, e, mode)).string);

    try body.setField(&world, e, mode, .{ .string = "static" });
    try testing.expectEqual(Body.Mode.static, world.get(Body, e).?.mode);
    try testing.expectEqualStrings("static", (try body.getField(&world, e, mode)).string);
}

test "an enum field advertises its choices" {
    // The inspector builds a dropdown from these, so an empty list would mean
    // a field nobody can edit.
    const body = test_registry.component("rigidbody").?;
    const choices = body.field("mode").?.choices;
    try testing.expectEqual(@as(usize, 2), choices.len);
    try testing.expectEqualStrings("static", choices[0]);
    try testing.expectEqualStrings("dynamic", choices[1]);

    // And nothing else claims to have any.
    try testing.expectEqual(@as(usize, 0), body.field("mass").?.choices.len);
}

test "a name no variant answers to is rejected" {
    var world: World = .init(testing.allocator);
    defer world.deinit();
    const e = try world.create();

    const body = test_registry.component("rigidbody").?;
    try body.addDefault(&world, e);
    const mode = body.fieldIndex("mode").?;

    // A scene from a newer build naming a variant this one lacks. Reporting it
    // beats defaulting to the first variant and quietly changing behaviour.
    try testing.expectError(
        error.TypeMismatch,
        body.setField(&world, e, mode, .{ .string = "kinematic" }),
    );
    try testing.expectError(
        error.TypeMismatch,
        body.setField(&world, e, mode, .{ .int = 1 }),
    );
    try testing.expectEqual(Body.Mode.dynamic, world.get(Body, e).?.mode);
}
