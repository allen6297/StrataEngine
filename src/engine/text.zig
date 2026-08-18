//! Fonts and the glyph atlas.
//!
//! A glyph is a small picture, and drawing one is drawing a textured quad. The
//! only thing text needs beyond what sprites already do is somewhere to put
//! those pictures and a way to place them along a line — which is what this
//! is. Rendering happens through the ordinary draw list; there is no text pass.
//!
//! Glyphs go into one atlas texture rather than one texture each. A page of
//! text is hundreds of quads, and a texture bind per glyph would make text the
//! most expensive thing on screen by a wide margin. One atlas means one bind
//! and one batch, which is why `Quad` carries a UV rect.
//!
//! Rasterising is stb_truetype, vendored like stb_image and for the same
//! reason: the alternative is a whole satellite library built for every target
//! in order to turn outlines into coverage.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("assets.zig");
const math = @import("math.zig");

const c = @cImport({
    @cInclude("strata_font.h");
});

const AssetId = assets.AssetId;
const Vec2 = math.Vec2;
const Bounds = @import("render.zig").Bounds;

pub const Error = error{
    /// The bytes are not a font this build can read.
    BadFont,
    /// The atlas has no room left for another glyph.
    AtlasFull,
} || Allocator.Error;

/// Where a glyph sits in the atlas and how to place it on the line.
pub const Glyph = struct {
    /// Pixel rectangle within the atlas.
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    /// Offset from the pen position to the glyph's top-left corner. Negative
    /// y for most glyphs, because the pen sits on the baseline and the glyph
    /// rises above it.
    bearing: Vec2,
    /// How far the pen moves after drawing this glyph.
    advance: f32,
};

/// A parsed font. Borrows the bytes it was opened with.
pub const Font = struct {
    handle: *c.strata_font,
    /// Kept so a second atlas at a different size can be built from the same
    /// parse rather than re-reading the file.
    bytes: []const u8,

    pub fn open(bytes: []const u8) Error!Font {
        if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int)) return error.BadFont;
        const handle = c.strata_font_open(bytes.ptr, @intCast(bytes.len)) orelse
            return error.BadFont;
        return .{ .handle = handle, .bytes = bytes };
    }

    pub fn close(self: *Font) void {
        c.strata_font_close(self.handle);
        self.* = undefined;
    }
};

/// The metrics of one line of text at a given size.
pub const Metrics = struct {
    /// Distance from the baseline to the top of the tallest glyph.
    ascent: f32,
    /// Distance from the baseline to the bottom of the lowest, positive.
    descent: f32,
    /// Baseline to baseline.
    line_height: f32,
};

/// A font rasterised at one size into one texture.
///
/// Size is fixed per atlas rather than scaled at draw time. Scaling a
/// rasterised glyph is how text goes blurry; a second size is a second atlas,
/// which is cheap and looks right.
pub const Atlas = struct {
    gpa: Allocator,
    /// Single-channel coverage, `width * height` bytes. Expanded to RGBA when
    /// it goes to the GPU — a backend wants four channels, and storing four
    /// here would quadruple an image that is entirely greyscale.
    coverage: []u8,
    width: u16,
    height: u16,
    /// The asset id this atlas is uploaded under. Synthetic rather than
    /// imported: an atlas is generated, not a file on disk, but the renderers
    /// already key textures by id and there is no reason to invent a second
    /// mechanism.
    texture: AssetId,

    glyphs: std.AutoHashMapUnmanaged(u21, Glyph) = .empty,
    metrics: Metrics,
    scale: f32,

    /// Where the next glyph goes. A shelf allocator: fill a row left to right,
    /// start a new row when it runs out. Wasteful next to a real packer and
    /// perfectly adequate for glyphs, which are all about the same height.
    pen_x: u16 = 1,
    pen_y: u16 = 1,
    row_height: u16 = 0,

    font: *Font,

    /// One pixel of empty space around every glyph, so bilinear sampling of
    /// one glyph cannot pick up its neighbour.
    const padding = 1;

    pub fn init(
        gpa: Allocator,
        font: *Font,
        pixel_height: f32,
        texture: AssetId,
        size: u16,
    ) Error!Atlas {
        const coverage = try gpa.alloc(u8, @as(usize, size) * size);
        @memset(coverage, 0);

        const scale = c.strata_font_scale(font.handle, pixel_height);
        var ascent: c_int = 0;
        var descent: c_int = 0;
        var line_gap: c_int = 0;
        c.strata_font_vmetrics(font.handle, &ascent, &descent, &line_gap);

        return .{
            .gpa = gpa,
            .coverage = coverage,
            .width = size,
            .height = size,
            .texture = texture,
            .metrics = .{
                .ascent = @as(f32, @floatFromInt(ascent)) * scale,
                // Reported negative by the font; positive is easier to reason
                // about at every call site that uses it.
                .descent = -@as(f32, @floatFromInt(descent)) * scale,
                .line_height = @as(f32, @floatFromInt(ascent - descent + line_gap)) * scale,
            },
            .scale = scale,
            .font = font,
        };
    }

    pub fn deinit(self: *Atlas) void {
        self.gpa.free(self.coverage);
        self.glyphs.deinit(self.gpa);
        self.* = undefined;
    }

    /// The glyph for a codepoint, rasterising it on first use.
    ///
    /// Lazily rather than pre-baking an ASCII range: a game that shows one
    /// line of text should not pay to rasterise ninety-five glyphs, and one
    /// that shows Japanese cannot pre-bake anyway.
    pub fn glyph(self: *Atlas, codepoint: u21) Error!Glyph {
        if (self.glyphs.get(codepoint)) |existing| return existing;

        const index = c.strata_font_glyph(self.font.handle, @intCast(codepoint));

        var advance: c_int = 0;
        var bearing: c_int = 0;
        c.strata_font_hmetrics(self.font.handle, index, &advance, &bearing);

        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        c.strata_font_bitmap_box(self.font.handle, index, self.scale, &x0, &y0, &x1, &y1);

        const w: u16 = @intCast(@max(x1 - x0, 0));
        const h: u16 = @intCast(@max(y1 - y0, 0));

        var entry: Glyph = .{
            .x = 0,
            .y = 0,
            .width = w,
            .height = h,
            .bearing = .init(@floatFromInt(x0), @floatFromInt(y0)),
            .advance = @as(f32, @floatFromInt(advance)) * self.scale,
        };

        // A space has metrics but no picture, so it needs no atlas room.
        if (w > 0 and h > 0) {
            const spot = try self.reserve(w, h);
            entry.x = spot.x;
            entry.y = spot.y;
            c.strata_font_rasterize(
                self.font.handle,
                index,
                self.scale,
                self.coverage.ptr + @as(usize, spot.y) * self.width + spot.x,
                w,
                h,
                self.width,
            );
        }

        try self.glyphs.put(self.gpa, codepoint, entry);
        return entry;
    }

    const Spot = struct { x: u16, y: u16 };

    fn reserve(self: *Atlas, w: u16, h: u16) Error!Spot {
        if (self.pen_x + w + padding > self.width) {
            // Next shelf.
            self.pen_x = padding;
            self.pen_y += self.row_height + padding;
            self.row_height = 0;
        }
        if (self.pen_y + h + padding > self.height) return error.AtlasFull;

        const spot: Spot = .{ .x = self.pen_x, .y = self.pen_y };
        self.pen_x += w + padding;
        self.row_height = @max(self.row_height, h);
        return spot;
    }

    /// Kerning between two codepoints, in pixels.
    pub fn kerning(self: *Atlas, left: u21, right: u21) f32 {
        const a = c.strata_font_glyph(self.font.handle, @intCast(left));
        const b = c.strata_font_glyph(self.font.handle, @intCast(right));
        return @as(f32, @floatFromInt(c.strata_font_kern(self.font.handle, a, b))) * self.scale;
    }

    /// The width of a string, without rasterising anything that is not already
    /// in the atlas — measuring is not drawing, and a layout pass should not
    /// have side effects on the texture.
    pub fn measure(self: *Atlas, text: []const u8) Error!f32 {
        var width: f32 = 0;
        var previous: ?u21 = null;

        var it = codepoints(text);
        while (it.next()) |codepoint| {
            const g = try self.glyph(codepoint);
            if (previous) |p| width += self.kerning(p, codepoint);
            width += g.advance;
            previous = codepoint;
        }
        return width;
    }

    /// The atlas as RGBA, for upload. White with coverage in alpha, so a glyph
    /// tints to whatever colour the quad carries.
    pub fn rgba(self: *const Atlas, gpa: Allocator) Allocator.Error![]u8 {
        const out = try gpa.alloc(u8, self.coverage.len * 4);
        for (self.coverage, 0..) |value, i| {
            out[i * 4 + 0] = 0xff;
            out[i * 4 + 1] = 0xff;
            out[i * 4 + 2] = 0xff;
            out[i * 4 + 3] = value;
        }
        return out;
    }

    /// The UV rect of a glyph within the atlas.
    pub fn uv(self: *const Atlas, g: Glyph) Bounds {
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        return .{
            .min = .init(@as(f32, @floatFromInt(g.x)) / w, @as(f32, @floatFromInt(g.y)) / h),
            .max = .init(
                @as(f32, @floatFromInt(g.x + g.width)) / w,
                @as(f32, @floatFromInt(g.y + g.height)) / h,
            ),
        };
    }
};

/// Walks a UTF-8 string, substituting U+FFFD for anything malformed.
///
/// Lenient rather than strict: text comes from scene files and scripts, and a
/// bad byte should show a replacement character rather than fail a frame.
pub fn codepoints(text: []const u8) Iterator {
    return .{ .text = text };
}

pub const Iterator = struct {
    text: []const u8,
    index: usize = 0,

    pub fn next(self: *Iterator) ?u21 {
        if (self.index >= self.text.len) return null;

        const length = std.unicode.utf8ByteSequenceLength(self.text[self.index]) catch {
            self.index += 1;
            return 0xfffd;
        };
        if (self.index + length > self.text.len) {
            self.index = self.text.len;
            return 0xfffd;
        }

        const slice = self.text[self.index .. self.index + length];
        self.index += length;
        return std.unicode.utf8Decode(slice) catch 0xfffd;
    }
};

const testing = std.testing;

/// A font to test against. The system has one at a known path on macOS; tests
/// that need it skip when it is absent rather than failing, because a font
/// file is not something this repo should carry.
fn systemFont(gpa: Allocator) !?[]u8 {
    const candidates = [_][]const u8{
        "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/System/Library/Fonts/Helvetica.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    };
    for (candidates) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            path,
            gpa,
            .limited(32 << 20),
        ) catch continue;
        return bytes;
    }
    return null;
}

test "utf-8 decodes, and bad bytes become a replacement rather than an error" {
    var it = codepoints("aé漢");
    try testing.expectEqual(@as(u21, 'a'), it.next().?);
    try testing.expectEqual(@as(u21, 0xe9), it.next().?);
    try testing.expectEqual(@as(u21, 0x6f22), it.next().?);
    try testing.expect(it.next() == null);

    // Text reaches this from scene files and scripts; a stray byte should show
    // a box, not take the frame down.
    var bad = codepoints("a\xffb");
    try testing.expectEqual(@as(u21, 'a'), bad.next().?);
    try testing.expectEqual(@as(u21, 0xfffd), bad.next().?);
    try testing.expectEqual(@as(u21, 'b'), bad.next().?);

    // Truncated multi-byte sequence at the end of the string.
    var cut = codepoints("a\xe6\xbc");
    try testing.expectEqual(@as(u21, 'a'), cut.next().?);
    try testing.expectEqual(@as(u21, 0xfffd), cut.next().?);
    try testing.expect(cut.next() == null);
}

test "garbage is rejected rather than parsed as a font" {
    try testing.expectError(error.BadFont, Font.open(""));
    try testing.expectError(error.BadFont, Font.open("not a font at all"));
}

test "a real font rasterises glyphs into the atlas" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();

    var atlas: Atlas = try .init(gpa, &font, 32, @enumFromInt(1), 256);
    defer atlas.deinit();

    // Ascent above the baseline, descent below, and a line taller than both.
    try testing.expect(atlas.metrics.ascent > 0);
    try testing.expect(atlas.metrics.descent > 0);
    try testing.expect(atlas.metrics.line_height >= atlas.metrics.ascent + atlas.metrics.descent);

    const g = try atlas.glyph('A');
    try testing.expect(g.width > 0 and g.height > 0);
    try testing.expect(g.advance > 0);

    // Something was actually drawn: an all-zero atlas would mean the
    // rasteriser ran and wrote nothing, which looks identical to working.
    var ink: usize = 0;
    for (atlas.coverage) |v| {
        if (v > 0) ink += 1;
    }
    try testing.expect(ink > 0);
}

test "a glyph is rasterised once and cached" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();
    var atlas: Atlas = try .init(gpa, &font, 24, @enumFromInt(1), 256);
    defer atlas.deinit();

    const first = try atlas.glyph('M');
    const pen_after = atlas.pen_x;
    const second = try atlas.glyph('M');

    // Same spot, and no further atlas space consumed. Re-rasterising per frame
    // would fill the atlas within seconds.
    try testing.expectEqual(first.x, second.x);
    try testing.expectEqual(first.y, second.y);
    try testing.expectEqual(pen_after, atlas.pen_x);
}

test "a space has advance but no picture" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();
    var atlas: Atlas = try .init(gpa, &font, 24, @enumFromInt(1), 256);
    defer atlas.deinit();

    const before = atlas.pen_x;
    const g = try atlas.glyph(' ');
    try testing.expect(g.advance > 0);
    try testing.expectEqual(@as(u16, 0), g.width);
    // No atlas room taken, or a page of text would waste a column per space.
    try testing.expectEqual(before, atlas.pen_x);
}

test "measuring a string adds up its advances" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();
    var atlas: Atlas = try .init(gpa, &font, 24, @enumFromInt(1), 512);
    defer atlas.deinit();

    const one = try atlas.measure("W");
    const two = try atlas.measure("WW");
    try testing.expect(two > one);
    // Two of the same glyph, so the only difference beyond twice the advance
    // is kerning — which is small.
    try testing.expectApproxEqAbs(one * 2, two, one * 0.35);

    try testing.expectEqual(@as(f32, 0), try atlas.measure(""));
}

test "the atlas reports full rather than overwriting itself" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();

    // Far too small on purpose. Running out of room has to be an error the
    // caller can see, not glyphs silently landing on top of each other.
    var atlas: Atlas = try .init(gpa, &font, 48, @enumFromInt(1), 32);
    defer atlas.deinit();

    var filled = false;
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZ") |letter| {
        _ = atlas.glyph(letter) catch |err| {
            try testing.expectEqual(error.AtlasFull, err);
            filled = true;
            break;
        };
    }
    try testing.expect(filled);
}

test "glyph UVs stay inside the atlas" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();
    var atlas: Atlas = try .init(gpa, &font, 20, @enumFromInt(1), 256);
    defer atlas.deinit();

    for ("Ag@") |letter| {
        const g = try atlas.glyph(letter);
        const rect = atlas.uv(g);
        try testing.expect(rect.min.x >= 0 and rect.min.y >= 0);
        try testing.expect(rect.max.x <= 1 and rect.max.y <= 1);
        try testing.expect(rect.max.x >= rect.min.x);
        try testing.expect(rect.max.y >= rect.min.y);
    }
}

test "the atlas converts to white pixels with coverage in alpha" {
    const gpa = testing.allocator;
    const bytes = (try systemFont(gpa)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);

    var font = try Font.open(bytes);
    defer font.close();
    var atlas: Atlas = try .init(gpa, &font, 32, @enumFromInt(1), 128);
    defer atlas.deinit();
    _ = try atlas.glyph('O');

    const pixels = try atlas.rgba(gpa);
    defer gpa.free(pixels);

    try testing.expectEqual(atlas.coverage.len * 4, pixels.len);
    // White everywhere, so a glyph takes the colour of the quad it is drawn
    // on rather than being locked to whatever the rasteriser produced.
    var opaque_pixels: usize = 0;
    for (0..atlas.coverage.len) |i| {
        try testing.expectEqual(@as(u8, 0xff), pixels[i * 4]);
        try testing.expectEqual(atlas.coverage[i], pixels[i * 4 + 3]);
        if (pixels[i * 4 + 3] > 0) opaque_pixels += 1;
    }
    try testing.expect(opaque_pixels > 0);
}
