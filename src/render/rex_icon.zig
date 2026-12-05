//! Built-in Rex glyph, independent of installed fonts. Source: images/rex/dinosaur.svg.
const std = @import("std");

pub const codepoint: u21 = 0xf0000;
pub const text = "\u{f0000}";
const mask = @embedFile("rex_icon_mask.bin");

/// Writes a top-down grayscale atlas cell. The glyph uses two cells, including
/// the spacer after it, to preserve the dinosaur's proportions.
pub export fn attyx_rasterize_rex_icon(pixels: [*]u8, width: c_int, height: c_int) void {
    if (width <= 0 or height <= 0) return;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    @memset(pixels[0 .. w * h], 0);
    const size = @max(1, @min(w, h) * 3 / 4);
    const left = (w - size) / 2;
    const top = (h - size) / 2;
    for (0..size) |y| {
        for (0..size) |x| {
            var coverage: u16 = 0;
            // Only edges are antialiased; the dinosaur's interior stays opaque.
            for (0..4) |sy| {
                for (0..4) |sx| {
                    const mx = (x * 4 + sx) * 128 / (size * 4);
                    const my = (y * 4 + sy) * 128 / (size * 4);
                    coverage += mask[my * 128 + mx];
                }
            }
            pixels[(top + y) * w + left + x] = @intCast(coverage / 16);
        }
    }
}

test "Rex icon has opaque fill, transparent cutouts and stable scaled rasterization" {
    try std.testing.expectEqual(@as(usize, 128 * 128), mask.len);
    for (mask) |pixel| try std.testing.expect(pixel == 0 or pixel == 255);
    // Forehead and eye, in the square source mask.
    try std.testing.expectEqual(@as(u8, 255), mask[40 * 128 + 90]);
    try std.testing.expectEqual(@as(u8, 0), mask[67 * 128 + 45]);
    for ([_][2]c_int{ .{ 20, 22 }, .{ 40, 44 }, .{ 80, 88 } }) |dims| {
        var pixels: [80 * 88 + 2]u8 = @splat(123);
        const len: usize = @intCast(dims[0] * dims[1]);
        attyx_rasterize_rex_icon(pixels[1..].ptr, dims[0], dims[1]);
        try std.testing.expectEqual(@as(u8, 123), pixels[0]);
        try std.testing.expectEqual(@as(u8, 123), pixels[len + 1]);
        try std.testing.expectEqual(@as(u8, 0), pixels[1]);
        try std.testing.expect(std.mem.indexOfScalar(u8, pixels[1 .. len + 1], 255) != null);
        var again: [80 * 88]u8 = undefined;
        attyx_rasterize_rex_icon(&again, dims[0], dims[1]);
        try std.testing.expectEqualSlices(u8, pixels[1 .. len + 1], again[0..len]);
    }
}
