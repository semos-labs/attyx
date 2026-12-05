const std = @import("std");
const Block = @import("layout.zig").Block;

/// IPC identities survive layout reordering; removed IDs are never reassigned.
pub const Identity = struct {
    blocks: [32]Block = undefined,
    ids: [32]u32 = undefined,
    count: u8 = 0,
    history: std.ArrayListUnmanaged(struct { block: Block, id: u32 }) = .{},

    pub fn deinit(self: *Identity, a: std.mem.Allocator) void {
        self.history.deinit(a);
    }

    pub fn update(self: *Identity, a: std.mem.Allocator, blocks: []const Block, next: *u32) !void {
        if (blocks.len > self.blocks.len) return error.RexLayoutTooLarge;
        try self.history.ensureUnusedCapacity(a, blocks.len);
        _ = try std.math.add(u32, next.*, @intCast(blocks.len));
        var ids: [32]u32 = undefined;
        for (blocks, 0..) |block, i| {
            ids[i] = for (self.history.items) |old| {
                if (std.mem.eql(u8, old.block.name(), block.name())) break old.id;
            } else blk: {
                const id = next.*;
                next.* += 1;
                self.history.appendAssumeCapacity(.{ .block = block, .id = id });
                break :blk id;
            };
        }
        @memcpy(self.blocks[0..blocks.len], blocks);
        @memcpy(self.ids[0..blocks.len], ids[0..blocks.len]);
        self.count = @intCast(blocks.len);
    }
};

test "rex IPC identities survive reordering without reusing closed pane IDs" {
    var identity = Identity{};
    defer identity.deinit(std.testing.allocator);
    var next: u32 = 0x80000000;
    const first = [_]Block{ try Block.init("a"), try Block.init("b") };
    try identity.update(std.testing.allocator, &first, &next);
    const a = identity.ids[0];
    const b = identity.ids[1];
    const reordered = [_]Block{ first[1], first[0], try Block.init("c") };
    try identity.update(std.testing.allocator, &reordered, &next);
    try std.testing.expectEqual(b, identity.ids[0]);
    try std.testing.expectEqual(a, identity.ids[1]);
    try identity.update(std.testing.allocator, &.{try Block.init("d")}, &next);
    try std.testing.expect(identity.ids[0] > b);
    try identity.update(std.testing.allocator, &first, &next);
    try std.testing.expectEqual(a, identity.ids[0]);
}
