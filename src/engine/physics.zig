//! 2D physics: components, and the server that drives Box2D from them.
//!
//! The components are the scene's account of what should exist; the server
//! owns what actually does. That split is what lets a scene be saved, loaded,
//! or undone without the solver ever knowing — the bodies are rebuilt from the
//! components, never the other way round.
//!
//! Only the runtime steps the server. The editor deliberately does not: a
//! scene that simulated while you were editing it would drift away from the
//! file on disk, and every nudge of a node would fight gravity.
//!
//! Units are metres and radians, matching Box2D. Pixels are a rendering
//! concern, so `pixels_per_metre` lives on the server rather than being baked
//! into the components — a project picks one scale and every body inherits it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const box2d = @import("physics/box2d.zig");
const c = box2d.c;

const ecs = @import("ecs.zig");
const math = @import("math.zig");
const scene = @import("scene.zig");
const tilemap = @import("tilemap.zig");

const Entity = ecs.Entity;
const World = ecs.World;
const Vec2 = math.Vec2;
const Transform2D = scene.Transform2D;

/// How a body responds to forces and to being moved.
pub const BodyType = enum(u8) {
    /// Never moves and never responds to collision. Floors and walls.
    static,
    /// Moved by setting its velocity; pushes dynamic bodies and is not pushed
    /// back. Moving platforms.
    kinematic,
    /// Fully simulated.
    dynamic,

    fn toBox2D(self: BodyType) c.b2BodyType {
        return switch (self) {
            .static => c.b2_staticBody,
            .kinematic => c.b2_kinematicBody,
            .dynamic => c.b2_dynamicBody,
        };
    }
};

pub const ShapeKind = enum(u8) {
    rectangle,
    circle,
};

/// A simulated body. Needs a `Transform2D` for its starting placement and a
/// `CollisionShape2D` — on the same entity or on a child — to have any extent.
pub const RigidBody2D = struct {
    /// `handle` is the server's business and means nothing in a scene file.
    pub const skip_fields = .{"handle"};

    body_type: BodyType = .dynamic,
    /// Multiplies world gravity for this body alone. Zero makes it float.
    gravity_scale: f32 = 1,
    linear_damping: f32 = 0,
    angular_damping: f32 = 0,
    /// Keeps the body upright. What a platformer character almost always
    /// wants, and awkward to achieve any other way.
    fixed_rotation: bool = false,

    /// Box2D's body id, packed. Zero means "not created yet", which is also
    /// the state after a scene load, so the server can create lazily.
    handle: u64 = 0,
};

/// The extent of a body. On the body's own entity for a single shape, or on
/// child entities for a compound one.
pub const CollisionShape2D = struct {
    kind: ShapeKind = .rectangle,
    /// Full width and height for a rectangle. Ignored by circles.
    size: Vec2 = .init(1, 1),
    /// Ignored by rectangles.
    radius: f32 = 0.5,
    density: f32 = 1,
    friction: f32 = 0.6,
    restitution: f32 = 0,
    /// Detects overlaps without resisting them. Trigger volumes.
    is_sensor: bool = false,
};

/// Box2D ids are structs; components store them packed into a u64 so the
/// component stays plain data with no C types in its layout.
fn packBody(id: c.b2BodyId) u64 {
    return @as(u64, @bitCast(@as(i64, id.index1))) << 32 |
        @as(u64, id.world0) << 16 |
        @as(u64, @as(u16, @bitCast(id.generation)));
}

fn unpackBody(packed_id: u64) c.b2BodyId {
    return .{
        .index1 = @intCast(packed_id >> 32),
        .world0 = @truncate(packed_id >> 16),
        .generation = @bitCast(@as(u16, @truncate(packed_id))),
    };
}

/// Two things started or stopped touching.
///
/// Reported per frame rather than per tick: a frame may run several ticks, and
/// gameplay wants "did I hit anything this frame", not one answer per solver
/// substep.
pub const Contact = struct {
    a: Entity,
    b: Entity,
    /// An overlap with a sensor rather than a solid collision. `a` is the
    /// sensor; without this the two are indistinguishable, and a trigger
    /// volume would read as a wall.
    sensor: bool = false,
};

/// Box2D holds a void pointer per body; the entity goes in it, offset by one
/// so that `Entity.none` — which is `maxInt(u64)` — lands on null rather than
/// on a valid-looking handle. A real entity is never `maxInt`, so the offset
/// never collides.
fn toUserData(e: Entity) ?*anyopaque {
    return @ptrFromInt(@intFromEnum(e) +% 1);
}

fn fromUserData(ptr: ?*anyopaque) Entity {
    const raw = @intFromPtr(ptr);
    if (raw == 0) return .none;
    return @enumFromInt(raw -% 1);
}

fn entityOfShape(shape: c.b2ShapeId) Entity {
    if (!c.b2Shape_IsValid(shape)) return .none;
    return fromUserData(c.b2Body_GetUserData(c.b2Shape_GetBody(shape)));
}

pub const Settings = struct {
    gravity: Vec2 = .init(0, 980),
    /// Scene units per physics metre. Scenes are authored in pixels, so the
    /// default treats 100px as a metre — the same convention Godot uses, and
    /// it keeps Box2D's solver in the range it was tuned for.
    pixels_per_metre: f32 = 100,
    /// Solver iterations per step. Four is Box2D's own recommendation.
    substeps: i32 = 4,
};

pub const Server2D = struct {
    world: c.b2WorldId,
    settings: Settings,
    /// Contacts that began and ended during the current frame. Cleared by
    /// `beginFrame`, appended to by every tick within it.
    began: std.ArrayList(Contact) = .empty,
    ended: std.ArrayList(Contact) = .empty,
    gpa: ?Allocator = null,

    pub fn init(settings: Settings) Server2D {
        var def = c.b2DefaultWorldDef();
        // Scene y grows downward, which is what a 2D screen does; Box2D has no
        // opinion, so gravity is simply positive-y here.
        def.gravity = .{
            .x = settings.gravity.x / settings.pixels_per_metre,
            .y = settings.gravity.y / settings.pixels_per_metre,
        };
        return .{ .world = c.b2CreateWorld(&def), .settings = settings };
    }

    /// Enables contact reporting. Without an allocator the server still
    /// simulates; it just has nowhere to put events, so it collects none.
    pub fn collectContacts(self: *Server2D, gpa: Allocator) void {
        self.gpa = gpa;
    }

    pub fn deinit(self: *Server2D) void {
        if (self.gpa) |gpa| {
            self.began.deinit(gpa);
            self.ended.deinit(gpa);
        }
        c.b2DestroyWorld(self.world);
        self.* = undefined;
    }

    /// Discards last frame's contacts. Call once per frame, before any ticks.
    pub fn beginFrame(self: *Server2D) void {
        self.began.clearRetainingCapacity();
        self.ended.clearRetainingCapacity();
    }

    fn toMetres(self: *const Server2D, v: Vec2) c.b2Vec2 {
        return .{
            .x = v.x / self.settings.pixels_per_metre,
            .y = v.y / self.settings.pixels_per_metre,
        };
    }

    fn toPixels(self: *const Server2D, v: c.b2Vec2) Vec2 {
        return .init(
            v.x * self.settings.pixels_per_metre,
            v.y * self.settings.pixels_per_metre,
        );
    }

    /// Creates bodies for entities that do not have one yet.
    ///
    /// Separate from `step` because a scene load, an undo, or a script
    /// spawning a node all produce bodiless components, and all of them want
    /// the same treatment on the next frame rather than special handling.
    pub fn sync(self: *Server2D, world: *World) void {
        const pool = world.pool(RigidBody2D) orelse return;

        for (pool.entities(), 0..) |e, i| {
            const body = &pool.values()[i];
            if (body.handle != 0) continue;

            const transform = world.get(Transform2D, e) orelse continue;

            // Seeded from the world transform, not the local one: a body
            // nested under a moved parent has to start where it appears on
            // screen, and the solver has no notion of a parent.
            var def = c.b2DefaultBodyDef();
            // A tile map's shapes are baked in map space and there are often
            // hundreds of them, so a dynamic one is never what anybody meant —
            // and `dynamic` is what the component defaults to, which made the
            // obvious scene drop the whole level through the world. Kinematic
            // is left alone: a moving platform built from tiles is coherent.
            const authored = if (body.body_type == .dynamic and world.has(tilemap.TileMap, e))
                BodyType.static
            else
                body.body_type;
            def.type = authored.toBox2D();
            def.position = self.toMetres(transform.world.origin);
            def.rotation = c.b2MakeRot(transform.world.rotation());
            def.gravityScale = body.gravity_scale;
            def.linearDamping = body.linear_damping;
            def.angularDamping = body.angular_damping;
            def.fixedRotation = body.fixed_rotation;

            const id = c.b2CreateBody(self.world, &def);
            // So a contact event can name the entity rather than a shape.
            c.b2Body_SetUserData(id, toUserData(e));
            body.handle = packBody(id);

            self.attachShapes(world, e, id);
        }
    }

    /// Attaches every `CollisionShape2D` belonging to `e`: one on the entity
    /// itself, plus one per child. Children rather than a shape list because
    /// that is how the scene tree already expresses "several of these", and it
    /// lets each shape carry its own offset in its transform.
    fn attachShapes(self: *Server2D, world: *World, e: Entity, id: c.b2BodyId) void {
        if (world.get(CollisionShape2D, e)) |shape| self.attachShape(shape, .{}, id);
        self.attachTiles(world, e, id);

        const node = world.get(scene.Node, e) orelse return;
        var child = node.first_child;
        while (child != .none) {
            defer child = if (world.get(scene.Node, child)) |n| n.next_sibling else .none;

            const shape = world.get(CollisionShape2D, child) orelse continue;
            // Local offset only: the body owns the world placement, so a
            // shape's own position is relative to it.
            const offset = if (world.get(Transform2D, child)) |t| t.position else Vec2{};
            self.attachShape(shape, offset, id);
        }
    }

    /// Attaches a box per run of solid tiles.
    ///
    /// A run rather than a tile: a floor a hundred tiles wide becomes one
    /// shape instead of a hundred, and the solver's broad phase never sees the
    /// difference except in how much less work it does. Box2D takes many
    /// shapes on one body, so a whole level is still one body.
    ///
    /// Silent when the grid will not decode. A malformed map is reported where
    /// it is drawn; failing here as well would say the same thing twice, and
    /// there is nothing useful to do about it in the middle of a sync.
    fn attachTiles(self: *Server2D, world: *World, e: Entity, id: c.b2BodyId) void {
        const gpa = self.gpa orelse return;
        const map = world.get(tilemap.TileMap, e) orelse return;
        tilemap.decode(gpa, map) catch return;

        var runs: std.ArrayList(tilemap.Run) = .empty;
        defer runs.deinit(gpa);
        tilemap.solidRuns(gpa, map.*, &runs) catch return;

        for (runs.items) |run| {
            const width = @as(f32, @floatFromInt(run.length)) * map.tile_size.x;
            const centre: Vec2 = .init(
                (@as(f32, @floatFromInt(run.x)) + @as(f32, @floatFromInt(run.length)) * 0.5) * map.tile_size.x,
                (@as(f32, @floatFromInt(run.y)) + 0.5) * map.tile_size.y,
            );

            var def = c.b2DefaultShapeDef();
            def.enableContactEvents = true;
            def.enableSensorEvents = true;

            const half = self.toMetres(.init(width * 0.5, map.tile_size.y * 0.5));
            const box = c.b2MakeOffsetBox(half.x, half.y, self.toMetres(centre), c.b2MakeRot(0));
            _ = c.b2CreatePolygonShape(id, &def, &box);
        }
    }

    fn attachShape(self: *Server2D, shape: *const CollisionShape2D, offset: Vec2, id: c.b2BodyId) void {
        var def = c.b2DefaultShapeDef();
        def.density = shape.density;
        def.material.friction = shape.friction;
        def.material.restitution = shape.restitution;
        def.isSensor = shape.is_sensor;
        // On by default rather than opt-in per shape. Box2D only reports a
        // sensor overlap when both the sensor and the visitor have it enabled,
        // so an opt-in flag is one nobody sets on the right side and triggers
        // silently never fire. Buffering costs something for a world with many
        // touching pairs; correctness first, and a switch later if it shows up
        // in a profile.
        def.enableContactEvents = true;
        def.enableSensorEvents = true;

        const centre = self.toMetres(offset);
        switch (shape.kind) {
            .rectangle => {
                // b2MakeOffsetBox takes half-extents; the component stores the
                // full size, which is what an inspector should show.
                const half = self.toMetres(shape.size.scaled(0.5));
                const box = c.b2MakeOffsetBox(half.x, half.y, centre, c.b2MakeRot(0));
                _ = c.b2CreatePolygonShape(id, &def, &box);
            },
            .circle => {
                const circle: c.b2Circle = .{
                    .center = centre,
                    .radius = shape.radius / self.settings.pixels_per_metre,
                };
                _ = c.b2CreateCircleShape(id, &def, &circle);
            },
        }
    }

    /// Advances the simulation by exactly `dt` and writes the result back to
    /// the transforms.
    ///
    /// The solver works in world space and the components store local space,
    /// so a nested body's result is pushed back through its parent's inverse.
    /// Without that a body under a moved parent would have the parent's
    /// transform applied twice.
    pub fn step(self: *Server2D, world: *World, dt: f32) void {
        c.b2World_Step(self.world, dt, self.settings.substeps);
        self.drainEvents();

        const pool = world.pool(RigidBody2D) orelse return;
        for (pool.entities(), pool.values()) |e, body| {
            if (body.handle == 0) continue;
            const transform = world.get(Transform2D, e) orelse continue;
            const id = unpackBody(body.handle);

            const world_position = self.toPixels(c.b2Body_GetPosition(id));
            // Wrapped to [-pi, pi] by Box2D, so a body that has spun several
            // times reports only where it currently points. Fine for drawing,
            // and worth knowing before using this to count revolutions.
            const world_rotation = c.b2Rot_GetAngle(c.b2Body_GetRotation(id));

            const parent = parentTransform(world, e);
            transform.position = parent.inverse().xform(world_position);
            transform.rotation = world_rotation - parent.rotation();

            // Kept in step so anything reading `world` between here and the
            // next propagation sees the result rather than the previous frame.
            transform.world = parent.mul(transform.local());
        }
    }

    /// Moves this tick's touch events into the frame's lists.
    ///
    /// Box2D's arrays are only valid until the next step, so they are copied
    /// rather than referenced — and copied as entities, since a shape id means
    /// nothing to the rest of the engine.
    fn drainEvents(self: *Server2D) void {
        const gpa = self.gpa orelse return;

        const contacts = c.b2World_GetContactEvents(self.world);
        for (0..@intCast(contacts.beginCount)) |i| {
            const ev = contacts.beginEvents[i];
            self.began.append(gpa, .{
                .a = entityOfShape(ev.shapeIdA),
                .b = entityOfShape(ev.shapeIdB),
            }) catch return;
        }
        for (0..@intCast(contacts.endCount)) |i| {
            const ev = contacts.endEvents[i];
            self.ended.append(gpa, .{
                .a = entityOfShape(ev.shapeIdA),
                .b = entityOfShape(ev.shapeIdB),
            }) catch return;
        }

        const sensors = c.b2World_GetSensorEvents(self.world);
        for (0..@intCast(sensors.beginCount)) |i| {
            const ev = sensors.beginEvents[i];
            self.began.append(gpa, .{
                .a = entityOfShape(ev.sensorShapeId),
                .b = entityOfShape(ev.visitorShapeId),
                .sensor = true,
            }) catch return;
        }
        for (0..@intCast(sensors.endCount)) |i| {
            const ev = sensors.endEvents[i];
            self.ended.append(gpa, .{
                .a = entityOfShape(ev.sensorShapeId),
                .b = entityOfShape(ev.visitorShapeId),
                .sensor = true,
            }) catch return;
        }
    }

    /// Whether the body is resting on something.
    ///
    /// Judged from current contact normals rather than from begin events,
    /// because standing still produces no events — an event-only answer says
    /// "not on the floor" for every frame after the one you landed on.
    ///
    /// A downward ray would be the other way to ask, and is worse here: it
    /// misses a body standing on the edge of a platform, and it needs a length
    /// that depends on the shape's size.
    pub fn isOnFloor(self: *const Server2D, body: *const RigidBody2D) bool {
        _ = self;
        if (body.handle == 0) return false;
        const id = unpackBody(body.handle);

        var contacts: [16]c.b2ContactData = undefined;
        const count = c.b2Body_GetContactData(id, &contacts, contacts.len);

        for (contacts[0..@intCast(count)]) |contact| {
            if (contact.manifold.pointCount == 0) continue;

            // The manifold normal runs from shape A to shape B. Ground is at
            // greater y, so being A means a floor is +y and being B means it
            // is -y. Not a magic sign: it is which side of the pair we are on.
            const normal = contact.manifold.normal;
            const mine = c.b2Shape_GetBody(contact.shapeIdA);
            const toward_ground = if (c.B2_ID_EQUALS(mine, id)) normal.y else -normal.y;

            // Mostly downward rather than exactly: a slope still counts as
            // floor, a wall does not.
            if (toward_ground > 0.7) return true;
        }
        return false;
    }

    /// Whether `e` began touching anything this frame.
    pub fn touchedThisFrame(self: *const Server2D, e: Entity) bool {
        for (self.began.items) |contact| {
            if (contact.a == e or contact.b == e) return true;
        }
        return false;
    }

    /// The world transform a body's position is relative to, or identity when
    /// it is a root or its parent has no 2D transform.
    fn parentTransform(world: *World, e: Entity) math.Affine2D {
        const node = world.get(scene.Node, e) orelse return .identity;
        if (node.parent == .none) return .identity;
        const parent = world.get(Transform2D, node.parent) orelse return .identity;
        return parent.world;
    }

    /// Metres per second, in scene units.
    pub fn velocity(self: *const Server2D, body: *const RigidBody2D) Vec2 {
        if (body.handle == 0) return .{};
        return self.toPixels(c.b2Body_GetLinearVelocity(unpackBody(body.handle)));
    }

    pub fn setVelocity(self: *const Server2D, body: *const RigidBody2D, v: Vec2) void {
        if (body.handle == 0) return;
        c.b2Body_SetLinearVelocity(unpackBody(body.handle), self.toMetres(v));
    }

    /// An instantaneous change in momentum, for jumps and knockback.
    pub fn applyImpulse(self: *const Server2D, body: *const RigidBody2D, v: Vec2) void {
        if (body.handle == 0) return;
        const id = unpackBody(body.handle);
        c.b2Body_ApplyLinearImpulseToCenter(id, self.toMetres(v), true);
    }
};

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}

test "a body id survives being packed into a component" {
    // The component stores a u64 rather than the C struct, so this is the one
    // place a mistake would corrupt every handle silently.
    const world = c.b2CreateWorld(&c.b2DefaultWorldDef());
    defer c.b2DestroyWorld(world);

    var def = c.b2DefaultBodyDef();
    def.type = c.b2_dynamicBody;
    const id = c.b2CreateBody(world, &def);

    const restored = unpackBody(packBody(id));
    try testing.expectEqual(id.index1, restored.index1);
    try testing.expectEqual(id.world0, restored.world0);
    try testing.expectEqual(id.generation, restored.generation);
    try testing.expect(c.b2Body_IsValid(restored));
}

const Fixture = struct {
    gpa: Allocator,
    world: World,
    tree: scene.Hierarchy,
    server: Server2D,

    fn init(gpa: Allocator, settings: Settings) Fixture {
        var self: Fixture = .{
            .gpa = gpa,
            .world = .init(gpa),
            .tree = .empty,
            .server = .init(settings),
        };
        self.server.collectContacts(gpa);
        return self;
    }

    fn deinit(self: *Fixture, gpa: Allocator) void {
        self.server.deinit();
        self.tree.deinit(gpa);
        self.world.deinit();
    }

    /// Depth buckets first, then world transforms — the index has to know the
    /// tree before propagation can walk it.
    fn settle(self: *Fixture) void {
        self.tree.refresh(&self.world, self.gpa) catch unreachable;
        scene.propagate2D(&self.tree, &self.world);
    }

    fn body(self: *Fixture, at: Vec2, b: RigidBody2D, shape: CollisionShape2D) !Entity {
        const e = try self.world.create();
        try self.tree.addRoot(&self.world, e);
        _ = try self.world.add(e, Transform2D{ .position = at });
        _ = try self.world.add(e, b);
        _ = try self.world.add(e, shape);
        return e;
    }

    /// The same order `app.step` uses: world transforms first, because the
    /// server reads them, then create, then tick.
    fn run(self: *Fixture, seconds: f32) void {
        self.settle();
        self.server.sync(&self.world);
        self.server.beginFrame();
        var t: f32 = 0;
        while (t < seconds) : (t += 1.0 / 60.0) self.server.step(&self.world, 1.0 / 60.0);
    }
};

test "a dynamic body falls and a static one does not" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const falling = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    const fixed = try fixture.body(.init(0, 500), .{ .body_type = .static }, .{ .size = .init(1000, 32) });

    fixture.run(0.5);

    // Gravity is positive-y, because scene y grows downward.
    try testing.expect(fixture.world.get(Transform2D, falling).?.position.y > 50);
    try testing.expectEqual(@as(f32, 500), fixture.world.get(Transform2D, fixed).?.position.y);
}

test "a falling body comes to rest on a floor" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const falling = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });

    // Long enough to fall 400px, land, and settle.
    fixture.run(4);

    // Resting on top of the floor: floor top is 380, so the box centre sits
    // near 364. A tolerance rather than an exact number because the solver
    // allows a little overlap by design.
    const y = fixture.world.get(Transform2D, falling).?.position.y;
    try testing.expect(y > 355 and y < 372);
}

test "gravity scale is per body" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const floats = try fixture.body(.init(0, 0), .{ .gravity_scale = 0 }, .{ .size = .init(32, 32) });
    const falls = try fixture.body(.init(100, 0), .{}, .{ .size = .init(32, 32) });

    fixture.run(1);

    try testing.expectEqual(@as(f32, 0), fixture.world.get(Transform2D, floats).?.position.y);
    try testing.expect(fixture.world.get(Transform2D, falls).?.position.y > 100);
}

test "a body without a shape is inert rather than a crash" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    // Legitimate mid-edit state: the component was added but the shape has not
    // been yet. A shape is what gives a body mass, and Box2D does not
    // integrate a massless body, so it sits still — which is the right answer
    // for something with no extent. What matters is that it is handled at all.
    const e = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, e);
    _ = try fixture.world.add(e, Transform2D{});
    _ = try fixture.world.add(e, RigidBody2D{});

    fixture.run(1);
    try testing.expectEqual(@as(f32, 0), fixture.world.get(Transform2D, e).?.position.y);

    // And it is a real body, so adding a shape later is all it needs.
    try testing.expect(fixture.world.get(RigidBody2D, e).?.handle != 0);
}

test "sync creates each body exactly once" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const e = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });

    // Called every frame, so a second call must be a no-op — otherwise a body
    // accumulates a duplicate shape per frame and its mass grows without
    // bound.
    fixture.settle();
    fixture.server.sync(&fixture.world);
    const handle = fixture.world.get(RigidBody2D, e).?.handle;
    fixture.server.sync(&fixture.world);
    try testing.expectEqual(handle, fixture.world.get(RigidBody2D, e).?.handle);

    try testing.expectEqual(
        @as(c_int, 1),
        c.b2Body_GetShapeCount(unpackBody(handle)),
    );
}

test "child shapes make a compound body" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const e = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, e);
    _ = try fixture.world.add(e, Transform2D{});
    _ = try fixture.world.add(e, RigidBody2D{});

    for (0..2) |i| {
        const child = try fixture.world.create();
        try fixture.tree.addRoot(&fixture.world, child);
        try fixture.tree.setParent(&fixture.world, child, e);
        _ = try fixture.world.add(child, Transform2D{
            .position = .init(@floatFromInt(i * 50), 0),
        });
        _ = try fixture.world.add(child, CollisionShape2D{ .size = .init(32, 32) });
    }

    fixture.settle();
    fixture.server.sync(&fixture.world);
    const handle = fixture.world.get(RigidBody2D, e).?.handle;
    try testing.expectEqual(
        @as(c_int, 2),
        c.b2Body_GetShapeCount(unpackBody(handle)),
    );
}

test "velocity round-trips through scene units" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{ .gravity = .{} });
    defer fixture.deinit(gpa);

    const e = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    fixture.settle();
    fixture.server.sync(&fixture.world);

    const body = fixture.world.get(RigidBody2D, e).?;
    fixture.server.setVelocity(body, .init(300, -150));

    const got = fixture.server.velocity(body);
    try testing.expectApproxEqAbs(@as(f32, 300), got.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -150), got.y, 0.01);

    // And it actually moves that far: 300 px/s for a second.
    fixture.run(1);
    try testing.expectApproxEqAbs(
        @as(f32, 300),
        fixture.world.get(Transform2D, e).?.position.x,
        5,
    );
}

test "pixels per metre changes scale, not behaviour" {
    const gpa = testing.allocator;

    // The same scene at two scales should fall the same distance in scene
    // units, or authoring in pixels would depend on a solver detail.
    var a: Fixture = .init(gpa, .{ .pixels_per_metre = 100 });
    defer a.deinit(gpa);
    var b: Fixture = .init(gpa, .{ .pixels_per_metre = 50 });
    defer b.deinit(gpa);

    const ea = try a.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    const eb = try b.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });

    a.run(1);
    b.run(1);

    try testing.expectApproxEqAbs(
        a.world.get(Transform2D, ea).?.position.y,
        b.world.get(Transform2D, eb).?.position.y,
        1,
    );
}

test "a body under a moved parent does not get its parent applied twice" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{ .gravity = .{} });
    defer fixture.deinit(gpa);

    // Parent at x=500. The child's local x is 0, so it should appear at 500
    // and stay there — not leap to 1000 as it would if the solver's world
    // answer were written straight back into the local field.
    const parent = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, parent);
    _ = try fixture.world.add(parent, Transform2D{ .position = .init(500, 0) });

    const child = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, child);
    try fixture.tree.setParent(&fixture.world, child, parent);
    _ = try fixture.world.add(child, Transform2D{});
    _ = try fixture.world.add(child, RigidBody2D{});
    _ = try fixture.world.add(child, CollisionShape2D{ .size = .init(32, 32) });

    fixture.run(0.5);

    const t = fixture.world.get(Transform2D, child).?;
    try testing.expectApproxEqAbs(@as(f32, 0), t.position.x, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 500), t.world.origin.x, 0.5);
}

test "a rotated parent maps the body's motion into local space" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{ .gravity = .init(0, 980) });
    defer fixture.deinit(gpa);

    // Parent rotated a quarter turn, so its local +x points along world +y. A
    // child falling in world space therefore travels along local +x, and the
    // local +y it would move along without the conversion stays untouched.
    const parent = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, parent);
    _ = try fixture.world.add(parent, Transform2D{ .rotation = std.math.pi / 2.0 });

    const child = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, child);
    try fixture.tree.setParent(&fixture.world, child, parent);
    _ = try fixture.world.add(child, Transform2D{});
    _ = try fixture.world.add(child, RigidBody2D{});
    _ = try fixture.world.add(child, CollisionShape2D{ .size = .init(32, 32) });

    fixture.run(0.5);

    const t = fixture.world.get(Transform2D, child).?;
    try testing.expect(t.position.x > 50);
    try testing.expectApproxEqAbs(@as(f32, 0), t.position.y, 1);
    // In world space it simply fell.
    try testing.expect(t.world.origin.y > 50);
    try testing.expectApproxEqAbs(@as(f32, 0), t.world.origin.x, 1);
}

test "a circle rests its own radius above the floor" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    // If the radius were ignored and a default box used instead, the resting
    // height would be wrong — which is the only way to tell from outside that
    // the circle shape was really created.
    const ball = try fixture.body(.init(0, 0), .{}, .{ .kind = .circle, .radius = 60 });
    _ = try fixture.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });

    fixture.run(4);

    // Floor top is 380, so a 60px radius rests near 320.
    const y = fixture.world.get(Transform2D, ball).?.position.y;
    try testing.expect(y > 315 and y < 325);
}

test "a circle rolls further down a slope than a box slides" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    // Rolling versus sliding is the clearest observable difference between the
    // two shapes, and comparing them in one world removes any dependence on
    // how long the run happens to be.
    const slope = try fixture.world.create();
    try fixture.tree.addRoot(&fixture.world, slope);
    _ = try fixture.world.add(slope, Transform2D{ .position = .init(0, 300), .rotation = 0.4 });
    _ = try fixture.world.add(slope, RigidBody2D{ .body_type = .static });
    _ = try fixture.world.add(slope, CollisionShape2D{ .size = .init(2000, 20), .friction = 1 });

    const ball = try fixture.body(.init(-400, 0), .{}, .{
        .kind = .circle,
        .radius = 30,
        .friction = 1,
    });
    const box = try fixture.body(.init(-400, -200), .{}, .{
        .size = .init(60, 60),
        .friction = 1,
    });

    fixture.run(2);

    const ball_t = fixture.world.get(Transform2D, ball).?;
    const box_t = fixture.world.get(Transform2D, box).?;

    // Both start at the same x; friction holds the box back and cannot hold
    // back something that rolls.
    try testing.expect(ball_t.position.x > box_t.position.x + 100);
    // The box barely moved at all, so this is rolling rather than the ball
    // simply being lighter or the slope steeper than intended.
    try testing.expectApproxEqAbs(@as(f32, -400), box_t.position.x, 20);

    // Not asserted on rotation: a rolling ball turns through many revolutions
    // and the angle comes back wrapped, so "turned a lot" and "barely turned"
    // are indistinguishable from the value alone.
}

test "restitution makes a body bounce" {
    const gpa = testing.allocator;

    var dead: Fixture = .init(gpa, .{});
    defer dead.deinit(gpa);
    var lively: Fixture = .init(gpa, .{});
    defer lively.deinit(gpa);

    inline for (.{ .{ &dead, 0.0 }, .{ &lively, 0.9 } }) |pair| {
        const f = pair[0];
        _ = try f.body(.init(0, 0), .{}, .{ .kind = .circle, .radius = 20, .restitution = pair[1] });
        _ = try f.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });
        // Long enough to fall and hit, short enough to still be mid-bounce.
        f.run(1.1);
    }

    const a = dead.world.get(Transform2D, dead.world.pool(RigidBody2D).?.entities()[0]).?;
    const b = lively.world.get(Transform2D, lively.world.pool(RigidBody2D).?.entities()[0]).?;
    // The bouncy one has been thrown back up, so it is higher on the screen.
    try testing.expect(b.position.y < a.position.y - 20);
}

test "a sensor detects without resisting" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const falling = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(0, 300), .{ .body_type = .static }, .{
        .size = .init(1000, 40),
        .is_sensor = true,
    });

    fixture.run(2);

    // Straight through: a trigger volume that stopped things would be a wall.
    try testing.expect(fixture.world.get(Transform2D, falling).?.position.y > 500);
}

test "a collision reports both entities" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const falling = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    const floor = try fixture.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });

    fixture.run(2);

    // Naming entities rather than shapes is the whole point: a shape id means
    // nothing to gameplay code.
    var found = false;
    for (fixture.server.began.items) |contact| {
        if ((contact.a == falling and contact.b == floor) or
            (contact.a == floor and contact.b == falling))
        {
            try testing.expect(!contact.sensor);
            found = true;
        }
    }
    try testing.expect(found);
    try testing.expect(fixture.server.touchedThisFrame(falling));
}

test "a sensor overlap is reported and marked as one" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const falling = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    const trigger = try fixture.body(.init(0, 300), .{ .body_type = .static }, .{
        .size = .init(1000, 40),
        .is_sensor = true,
    });

    fixture.run(2);

    // A trigger that cannot be detected is not a trigger. This is the test the
    // is_sensor flag was missing when it was added.
    var overlaps: usize = 0;
    for (fixture.server.began.items) |contact| {
        if (!contact.sensor) continue;
        // The sensor is always `a`, so which one is the trigger is not a guess.
        try testing.expectEqual(trigger, contact.a);
        try testing.expectEqual(falling, contact.b);
        overlaps += 1;
    }
    try testing.expectEqual(@as(usize, 1), overlaps);

    // And it passed through, so the overlap really was a sensor.
    try testing.expect(fixture.world.get(Transform2D, falling).?.position.y > 500);
}

test "leaving a sensor reports an end" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    _ = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(0, 300), .{ .body_type = .static }, .{
        .size = .init(40, 40),
        .is_sensor = true,
    });

    // Long enough to fall in and out again — "still inside" and "left" are
    // different questions and a game needs both.
    fixture.run(3);

    var ends: usize = 0;
    for (fixture.server.ended.items) |contact| {
        if (contact.sensor) ends += 1;
    }
    try testing.expectEqual(@as(usize, 1), ends);
}

test "contacts are per frame, not cumulative" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    _ = try fixture.body(.init(0, 0), .{}, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });

    fixture.run(2);
    try testing.expect(fixture.server.began.items.len > 0);

    // A frame in which nothing new happened reports nothing, or "did I just
    // land" would stay true forever.
    fixture.server.beginFrame();
    fixture.server.step(&fixture.world, 1.0 / 60.0);
    try testing.expectEqual(@as(usize, 0), fixture.server.began.items.len);
}

test "a server with no allocator simulates but collects nothing" {
    const gpa = testing.allocator;
    var world: World = .init(gpa);
    defer world.deinit();
    var tree: scene.Hierarchy = .empty;
    defer tree.deinit(gpa);

    // Contact collection is opt-in, so a headless tool that only wants
    // positions does not pay for event buffering it will never read.
    var server: Server2D = .init(.{});
    defer server.deinit();

    const e = try world.create();
    try tree.addRoot(&world, e);
    _ = try world.add(e, Transform2D{});
    _ = try world.add(e, RigidBody2D{});
    _ = try world.add(e, CollisionShape2D{ .size = .init(32, 32) });

    try tree.refresh(&world, gpa);
    scene.propagate2D(&tree, &world);
    server.sync(&world);
    for (0..60) |_| server.step(&world, 1.0 / 60.0);

    try testing.expect(world.get(Transform2D, e).?.position.y > 100);
    try testing.expectEqual(@as(usize, 0), server.began.items.len);
}

test "on-floor is true while resting and false in the air" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{});
    defer fixture.deinit(gpa);

    const walker = try fixture.body(.init(0, 0), .{ .fixed_rotation = true }, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(0, 400), .{ .body_type = .static }, .{ .size = .init(1000, 40) });

    // Mid-fall: nothing under it yet.
    fixture.run(0.2);
    try testing.expect(!fixture.server.isOnFloor(fixture.world.get(RigidBody2D, walker).?));

    // Landed and settled. Standing still produces no contact events at all,
    // so this is exactly the case an event-driven answer gets wrong.
    fixture.run(3);
    try testing.expect(fixture.server.isOnFloor(fixture.world.get(RigidBody2D, walker).?));
}

test "a wall is not a floor" {
    const gpa = testing.allocator;
    var fixture: Fixture = .init(gpa, .{ .gravity = .init(600, 0) });
    defer fixture.deinit(gpa);

    // Gravity pulls sideways, so the body ends up pressed against a vertical
    // surface. Touching is not standing, and a character that could jump off
    // a wall it happened to brush would be a bug.
    const slider = try fixture.body(.init(0, 0), .{ .fixed_rotation = true }, .{ .size = .init(32, 32) });
    _ = try fixture.body(.init(300, 0), .{ .body_type = .static }, .{ .size = .init(40, 1000) });

    fixture.run(3);

    try testing.expect(fixture.server.touchedThisFrame(slider) or
        fixture.world.get(Transform2D, slider).?.position.x > 200);
    try testing.expect(!fixture.server.isOnFloor(fixture.world.get(RigidBody2D, slider).?));
}
