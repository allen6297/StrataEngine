//! SDL 3: window, events, and the frame clock.
//!
//! SDL is built from source as a Zig package rather than linked from the
//! system, so `strata_runtime` can be cross-compiled to any target at export
//! time. A system SDL would mean needing a matching one installed for every
//! target you export to, which is the thing the Zig toolchain otherwise makes
//! unnecessary.
//!
//! Everything SDL touches stays behind this file. The rest of the engine sees
//! Strata types.

const std = @import("std");

const Vec2 = @import("math.zig").Vec2;

pub const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

pub const Error = error{
    InitFailed,
    WindowCreationFailed,
};

/// The last SDL error, for diagnostics. Borrowed from SDL's thread-local
/// buffer, so copy it if it needs to outlive the next SDL call.
pub fn lastError() []const u8 {
    return std.mem.span(c.SDL_GetError());
}

pub const Key = enum(u32) {
    unknown = 0,
    escape = c.SDLK_ESCAPE,
    space = c.SDLK_SPACE,
    z = c.SDLK_Z,
    y = c.SDLK_Y,
    s = c.SDLK_S,
    _,
};

/// What happened between one frame and the next.
pub const Input = struct {
    /// The window manager asked the app to close.
    quit: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    /// Seconds since the previous frame.
    dt: f32 = 0,

    keys_pressed: [8]Key = @splat(.unknown),
    keys_pressed_len: u8 = 0,
    ctrl: bool = false,
    shift: bool = false,

    /// Pointer position in the same pixel space `width` and `height` are in,
    /// which is the space the draw list and UI rectangles use. SDL reports the
    /// mouse in window units, so this is scaled by the pixel density — on a
    /// HiDPI display the two differ by a factor of two and a UI hit test would
    /// land at half the distance from the corner it should.
    mouse: Vec2 = .{},
    /// Left button, held rather than edge-triggered. Edges are derived by
    /// whoever needs them, the same way the keyboard's are.
    mouse_down: bool = false,

    pub fn pressed(self: *const Input, key: Key) bool {
        for (self.keys_pressed[0..self.keys_pressed_len]) |k| {
            if (k == key) return true;
        }
        return false;
    }
};

/// Whether a key is held right now, by SDL's name for it ("Left", "Space",
/// "A"). Names rather than an enum so scripts can ask for any key without the
/// engine enumerating the keyboard.
///
/// This is held state, which is what gameplay wants. `Input.pressed` is
/// edge-triggered — it answers "was it pressed this frame", a different
/// question.
pub fn isKeyDownNamed(name: [:0]const u8) bool {
    const key = c.SDL_GetKeyFromName(name.ptr);
    if (key == c.SDLK_UNKNOWN) return false;

    const scancode = c.SDL_GetScancodeFromKey(key, null);
    if (scancode == c.SDL_SCANCODE_UNKNOWN) return false;

    var count: c_int = 0;
    const state = c.SDL_GetKeyboardState(&count);
    // Null before SDL video is initialised, which is the case in tests and in
    // headless runs.
    if (state == null or @as(c_int, @intCast(scancode)) >= count) return false;
    return state[@intCast(scancode)];
}

pub const WindowOptions = struct {
    title: [:0]const u8 = "Strata",
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
};

pub const Window = struct {
    handle: *c.SDL_Window,
    last_ticks: u64,

    pub fn open(options: WindowOptions) Error!Window {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_EVENTS)) {
            return error.InitFailed;
        }
        errdefer c.SDL_Quit();

        var flags: c.SDL_WindowFlags = 0;
        if (options.resizable) flags |= c.SDL_WINDOW_RESIZABLE;

        const handle = c.SDL_CreateWindow(
            options.title.ptr,
            @intCast(options.width),
            @intCast(options.height),
            flags,
        ) orelse return error.WindowCreationFailed;

        return .{ .handle = handle, .last_ticks = c.SDL_GetTicksNS() };
    }

    pub fn close(self: *Window) void {
        c.SDL_DestroyWindow(self.handle);
        c.SDL_Quit();
        self.* = undefined;
    }

    /// Drains the event queue and measures the frame interval.
    pub fn poll(self: *Window) Input {
        var input: Input = .{};

        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            switch (event.type) {
                c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => input.quit = true,
                c.SDL_EVENT_KEY_DOWN => {
                    if (event.key.repeat) continue;
                    if (input.keys_pressed_len < input.keys_pressed.len) {
                        input.keys_pressed[input.keys_pressed_len] = @enumFromInt(event.key.key);
                        input.keys_pressed_len += 1;
                    }
                },
                else => {},
            }
        }

        const mods = c.SDL_GetModState();
        input.ctrl = (mods & (c.SDL_KMOD_CTRL | c.SDL_KMOD_GUI)) != 0;
        input.shift = (mods & c.SDL_KMOD_SHIFT) != 0;

        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(self.handle, &w, &h);
        input.width = @intCast(@max(w, 0));
        input.height = @intCast(@max(h, 0));

        var mx: f32 = 0;
        var my: f32 = 0;
        const buttons = c.SDL_GetMouseState(&mx, &my);
        input.mouse_down = (buttons & c.SDL_BUTTON_LMASK) != 0;

        // Into pixels, to match `width` and `height` above. A density of zero
        // means SDL could not say, which is not a reason to put the pointer in
        // the corner.
        const density = c.SDL_GetWindowPixelDensity(self.handle);
        const scale = if (density > 0) density else 1;
        input.mouse = .init(mx * scale, my * scale);

        const now = c.SDL_GetTicksNS();
        const elapsed = now -| self.last_ticks;
        self.last_ticks = now;
        input.dt = @as(f32, @floatFromInt(elapsed)) / std.time.ns_per_s;

        return input;
    }
};

test "SDL is linked and reports a version" {
    // Cheap, headless, and it catches the whole build wiring going wrong.
    const version = c.SDL_GetVersion();
    try std.testing.expect(version >= 3 * 1000000);
}
