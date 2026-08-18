//! Decoding image bytes to RGBA pixels.
//!
//! Thin on purpose: stb_image does the work, this owns the boundary. Pixels
//! come back as 8-bit RGBA regardless of what the file held, because the GPU
//! pipeline wants RGBA and handling every source layout downstream would be
//! pointless.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @cImport({
    @cInclude("strata_image.h");
});

pub const Error = error{
    DecodeFailed,
    /// Dimensions that would overflow the pixel buffer size.
    ImageTooLarge,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// Tightly packed RGBA, `width * height * 4` bytes.
    pixels: []const u8,

    /// Frees the buffer stb allocated. Not a Zig allocator, so this cannot use
    /// one — hence a dedicated free rather than a caller-supplied allocator.
    pub fn deinit(self: *Image) void {
        c.strata_image_free(@constCast(@ptrCast(self.pixels.ptr)));
        self.* = undefined;
    }
};

/// Decodes PNG or JPEG bytes.
///
/// The bytes are untrusted — they come from a project directory or a pack file
/// — so a failure here is ordinary and returns an error rather than trapping.
pub fn decode(bytes: []const u8) Error!Image {
    if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int)) return error.DecodeFailed;

    var width: c_int = 0;
    var height: c_int = 0;
    const pixels = c.strata_image_decode(
        bytes.ptr,
        @intCast(bytes.len),
        &width,
        &height,
    ) orelse return error.DecodeFailed;

    if (width <= 0 or height <= 0) {
        c.strata_image_free(pixels);
        return error.DecodeFailed;
    }

    const w: u64 = @intCast(width);
    const h: u64 = @intCast(height);
    const total = w * h * 4;
    if (total > std.math.maxInt(usize)) {
        c.strata_image_free(pixels);
        return error.ImageTooLarge;
    }

    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .pixels = pixels[0..@intCast(total)],
    };
}

/// Why the last decode failed. Borrowed from stb, valid until the next call.
pub fn lastError() []const u8 {
    return std.mem.span(c.strata_image_error());
}

const testing = std.testing;

/// A 2x2 PNG: red, green / blue, opaque white. Small enough to embed, real
/// enough to prove the decoder is wired up rather than stubbed.
const tiny_png = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
    0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x72, 0xb6, 0x0d, 0x24, 0x00, 0x00, 0x00,
    0x18, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
    0x9f, 0x81, 0x81, 0xe1, 0x3f, 0x03, 0x03, 0xc3, 0x7f, 0x06, 0x00, 0x2a,
    0x0b, 0x06, 0x03, 0x94, 0x8f, 0x9a, 0x8c, 0x00, 0x00, 0x00, 0x00, 0x49,
    0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
};

test "a real PNG decodes to RGBA" {
    var img = try decode(&tiny_png);
    defer img.deinit();

    try testing.expectEqual(@as(u32, 2), img.width);
    try testing.expectEqual(@as(u32, 2), img.height);
    // Four channels regardless of what the file stored.
    try testing.expectEqual(@as(usize, 2 * 2 * 4), img.pixels.len);
    // Every pixel is opaque in this image, which is enough to show the alpha
    // channel is real rather than zero-filled.
    try testing.expectEqual(@as(u8, 0xff), img.pixels[3]);
}

test "garbage is rejected rather than trusted" {
    try testing.expectError(error.DecodeFailed, decode(""));
    try testing.expectError(error.DecodeFailed, decode("not an image at all"));

    // A valid PNG header followed by nothing: the shape most likely to trip a
    // decoder that trusts its input.
    try testing.expectError(error.DecodeFailed, decode(tiny_png[0..12]));
    try testing.expect(lastError().len > 0);
}

test "a truncated PNG fails cleanly" {
    // Cut mid-IDAT, which a naive decoder would read past.
    try testing.expectError(error.DecodeFailed, decode(tiny_png[0 .. tiny_png.len - 20]));
}
