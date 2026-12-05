const std = @import("std");

/// Bounded little-endian reads from an untrusted snapshot record.
pub const Reader = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.offset) return error.TruncatedSnapshot;
        const result = self.bytes[self.offset..][0..n];
        self.offset += n;
        return result;
    }

    pub fn int(self: *Reader, comptime T: type) !T {
        const bytes = try self.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    pub fn string(self: *Reader) ![]const u8 {
        return self.take(try self.int(u32));
    }

    pub fn end(self: Reader) !void {
        if (self.offset != self.bytes.len) return error.InvalidSnapshot;
    }
};

pub fn scalar(value: u32) !u21 {
    if (value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return error.InvalidSnapshot;
    return @intCast(value);
}

test "bounded reads reject truncation and trailing data" {
    var r = Reader{ .bytes = &.{ 1, 2, 3 } };
    try std.testing.expectEqual(@as(u16, 513), try r.int(u16));
    try std.testing.expectError(error.TruncatedSnapshot, r.int(u16));
    try std.testing.expectError(error.InvalidSnapshot, r.end());
    _ = try r.int(u8);
    try r.end();
    try std.testing.expectError(error.InvalidSnapshot, scalar(0xd800));
    try std.testing.expectError(error.InvalidSnapshot, scalar(0x110000));
}
