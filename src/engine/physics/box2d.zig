//! The Box2D boundary.
//!
//! Box2D 3.x is plain C with handle-based ids rather than pointers, which
//! suits an ECS: a body id is a small value that can live in a component
//! without the engine owning a pointer into the solver's arenas.
//!
//! Nothing outside `physics/` should import this.

const std = @import("std");

pub const c = @cImport({
    @cInclude("box2d/box2d.h");
});

test "box2d links and simulates gravity" {
    // Cheap, headless, and it catches the whole build wiring going wrong —
    // the same role the SDL version check plays for the platform layer.
    var world_def = c.b2DefaultWorldDef();
    world_def.gravity = .{ .x = 0, .y = -10 };
    const world = c.b2CreateWorld(&world_def);
    defer c.b2DestroyWorld(world);

    var body_def = c.b2DefaultBodyDef();
    body_def.type = c.b2_dynamicBody;
    body_def.position = .{ .x = 0, .y = 100 };
    const body = c.b2CreateBody(world, &body_def);

    const box = c.b2MakeBox(1, 1);
    var shape_def = c.b2DefaultShapeDef();
    _ = c.b2CreatePolygonShape(body, &shape_def, &box);

    for (0..60) |_| c.b2World_Step(world, 1.0 / 60.0, 4);

    // A second of freefall under -10 is about five metres.
    const p = c.b2Body_GetPosition(body);
    try std.testing.expect(p.y < 100 - 4);
    try std.testing.expect(p.y > 100 - 7);
}
