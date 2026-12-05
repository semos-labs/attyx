const std = @import("std");
const snapshot = @import("snapshot.zig");
const fixture = @embedFile("fixtures/complete-v1.bin");

test "native decoder restores upstream alternate screen, primary screen and history" {
    var result = try snapshot.decode(std.testing.allocator, fixture, 100);
    defer result.engine.deinit();
    const s = &result.engine.state;
    try std.testing.expectEqual(fixture.len, result.consumed);
    try std.testing.expectEqual(@as(usize, 2), s.ring.cols);
    try std.testing.expectEqual(@as(usize, 3), s.ring.screen_rows);
    try std.testing.expect(s.alt_active);
    try std.testing.expect(s.bracketed_paste);
    try std.testing.expectEqualStrings("complete snapshot", s.title.?);
    try std.testing.expectEqualStrings("file:///tmp/snapshot", s.working_directory.?);
    try std.testing.expectEqual(@as(u21, 'r'), s.ring.getScreenCell(0, 0).char);
    try std.testing.expectEqual(@as(usize, 4), s.ring.scrollbackCount());
    s.apply(.leave_alt_screen);
    try std.testing.expectEqual(@as(u21, 'C'), s.ring.getScreenCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'D'), s.ring.getScreenCell(1, 0).char);
    try std.testing.expectEqual(@as(u21, 'E'), s.ring.getScreenCell(2, 0).char);
}

test "unknown records are skipped while native graphics are restored" {
    var result = try snapshot.decode(std.testing.allocator, @embedFile("fixtures/unknown-records-v1.bin"), 100);
    defer result.engine.deinit();
    try std.testing.expect(result.engine.state.graphics_store.?.images.count() > 0);
}

test "snapshot boundary survives every transport split and excludes live output" {
    for (0..fixture.len) |n| try std.testing.expectEqual(@as(?usize, null), try snapshot.completeLength(fixture[0..n]));
    const joined = fixture.* ++ "live output";
    try std.testing.expectEqual(@as(?usize, fixture.len), try snapshot.completeLength(joined));
}

test "snapshot rejects corruption, unsupported versions and oversized records" {
    var damaged = fixture.*;
    damaged[20] ^= 1;
    try std.testing.expectError(error.SnapshotChecksum, snapshot.decode(std.testing.allocator, &damaged, 100));
    damaged = fixture.*;
    damaged[8] = 2;
    try std.testing.expectError(error.UnsupportedSnapshot, snapshot.completeLength(&damaged));
    damaged = fixture.*;
    @memset(damaged[12..16], 255);
    try std.testing.expectError(error.SnapshotTooLarge, snapshot.completeLength(&damaged));
}

test "native snapshot decoding releases partial allocations on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeFixture, .{});
}

fn decodeFixture(a: std.mem.Allocator) !void {
    var result = try snapshot.decode(a, fixture, 100);
    defer result.engine.deinit();
}

fn replaceRecord(a: std.mem.Allocator, tag: u16, payload: []const u8) ![]u8 {
    var offset: usize = 10;
    while (offset < fixture.len) {
        const length = std.mem.readInt(u32, fixture[offset + 2 ..][0..4], .little);
        if (std.mem.readInt(u16, fixture[offset..][0..2], .little) == tag) {
            const result = try a.alloc(u8, fixture.len - length + payload.len);
            @memcpy(result[0..offset], fixture[0..offset]);
            std.mem.writeInt(u16, result[offset..][0..2], tag, .little);
            std.mem.writeInt(u32, result[offset + 2 ..][0..4], @intCast(payload.len), .little);
            @memcpy(result[offset + 10 ..][0..payload.len], payload);
            var crc = std.hash.crc.Crc32Iscsi.init();
            crc.update(result[offset..][0..6]);
            crc.update(payload);
            std.mem.writeInt(u32, result[offset + 6 ..][0..4], crc.final(), .little);
            @memcpy(result[offset + 10 + payload.len ..], fixture[offset + 10 + length ..]);
            return result;
        }
        offset += 10 + length;
    }
    return error.MissingRecord;
}

test "snapshot restores parser continuation before subsequent live bytes" {
    const cases = .{
        .{ "\x1b[31", "m", @import("../term/parser.zig").State.csi_state },
        .{ "\x1b]2;new title", "\x1b\\", @import("../term/parser.zig").State.osc },
    };
    inline for (cases) |case| {
        const bytes = try replaceRecord(std.testing.allocator, 7, case[0]);
        defer std.testing.allocator.free(bytes);
        var result = try snapshot.decode(std.testing.allocator, bytes, 100);
        defer result.engine.deinit();
        try std.testing.expectEqual(case[2], result.engine.parser.state);
        result.engine.feed(case[1]);
        try std.testing.expectEqual(@import("../term/parser.zig").State.ground, result.engine.parser.state);
    }
    const invalid = try replaceRecord(std.testing.allocator, 7, "visible");
    defer std.testing.allocator.free(invalid);
    try std.testing.expectError(error.InvalidContinuation, snapshot.decode(std.testing.allocator, invalid, 100));
}

test "snapshot rejects bad ordering and declared page counts after valid checksums" {
    const invalid = try replaceRecord(std.testing.allocator, 4, &.{ 0, 0, 1, 0, 0, 0 });
    defer std.testing.allocator.free(invalid);
    // The original history contains more than the replacement's one page.
    if (snapshot.decode(std.testing.allocator, invalid, 100)) |restored| {
        var engine = restored.engine;
        engine.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    const nonempty_finish = try replaceRecord(std.testing.allocator, 6, "x");
    defer std.testing.allocator.free(nonempty_finish);
    try std.testing.expectError(error.InvalidSnapshot, snapshot.decode(std.testing.allocator, nonempty_finish, 100));
}

test "upstream page restores sparse styles, links and combining marks" {
    const page = @import("snapshot_page.zig");
    var engine = try @import("../term/engine.zig").Engine.init(std.testing.allocator, 2, 3, 0);
    defer engine.deinit();
    const decoded = try page.decode(@embedFile("fixtures/page-v1.bin"), &engine.state);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u21, 'A'), decoded.cells[0].char);
    try std.testing.expect(decoded.cells[0].style.bold);
    try std.testing.expectEqualStrings("alpha", engine.state.getLinkUri(decoded.cells[0].link_id).?);
    try std.testing.expectEqualStrings("beta", engine.state.getLinkUri(decoded.cells[1].link_id).?);
    try std.testing.expectEqual(@as(u21, 0x301), decoded.cells[3].combining[0]);
    try std.testing.expectEqual(@as(u21, 0x302), decoded.cells[3].combining[1]);
    try std.testing.expectEqual(@as(u21, 0), decoded.cells[1].char);
}

test "page rejects every truncation without leaking hyperlinks or styles" {
    const bytes = @embedFile("fixtures/page-v1.bin");
    for (0..bytes.len) |n| {
        var engine = try @import("../term/engine.zig").Engine.init(std.testing.allocator, 2, 3, 0);
        defer engine.deinit();
        if (@import("snapshot_page.zig").decode(bytes[0..n], &engine.state)) |page| {
            page.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "stream commits only complete snapshots at every byte boundary" {
    const Engine = @import("../term/engine.zig").Engine;
    const Stream = @import("stream.zig").Stream;
    for (0..fixture.len) |n| {
        var engine = try Engine.init(std.testing.allocator, 1, 1, 0);
        defer engine.deinit();
        engine.feed("Z");
        var stream = Stream{ .allocator = std.testing.allocator, .nonce = 42 };
        defer stream.deinit();
        try stream.push(&engine, fixture[0..n], 10);
        try std.testing.expect(!stream.ready);
        try std.testing.expectEqual(@as(u21, 'Z'), engine.state.ring.getScreenCell(0, 0).char);
        try stream.push(&engine, fixture[n..], 10);
        try std.testing.expect(stream.ready);
        try std.testing.expectEqual(@as(u21, 'r'), engine.state.ring.getScreenCell(0, 0).char);
    }
}

test "upstream graphics fixtures restore placement, payload ordering and alternate buffers" {
    inline for (.{ "kitty-placed", "kitty-source-rect", "kitty-virtual", "kitty-relative", "kitty-history", "kitty-payload-in-history", "kitty-alternate", "kitty-animation", "kitty-loading" }) |name| {
        var result = try snapshot.decode(std.testing.allocator, @embedFile("fixtures/" ++ name ++ "-v1.bin"), 100);
        defer result.engine.deinit();
        try std.testing.expect(result.engine.state.graphics_store != null);
    }
}

test "graphics snapshot releases all partially allocated image state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeGraphics, .{});
}

fn decodeGraphics(a: std.mem.Allocator) !void {
    var result = try snapshot.decode(a, @embedFile("fixtures/kitty-placed-v1.bin"), 100);
    defer result.engine.deinit();
    const store = result.engine.state.graphics_store.?;
    try std.testing.expectEqual(@as(usize, 1), store.images.count());
    try std.testing.expectEqual(@as(usize, 1), store.placements.items.len);
    const img = store.getImage(1).?;
    try std.testing.expectEqual(@as(u32, 8), img.width);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.pixels[0..4]);
}
