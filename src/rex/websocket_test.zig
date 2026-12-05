const std = @import("std");
const ws = @import("websocket.zig");
const Pair = struct {
    client: ws.Connection,
    server: std.net.Stream,
    fn init() !Pair {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
        return .{ .client = .{ .stream = .{ .handle = fds[0] }, .allocator = std.testing.allocator }, .server = .{ .handle = fds[1] } };
    }
    fn deinit(self: *Pair) void {
        self.client.close();
        self.server.close();
    }
};

test "WebSocket joins fragments around a ping and masks its pong" {
    var pair = try Pair.init();
    defer pair.deinit();
    try pair.server.writeAll(&.{ 0x01, 2, 'h', 'e', 0x89, 1, '!', 0x80, 3, 'l', 'l', 'o' });
    const message = try pair.client.receive();
    defer std.testing.allocator.free(message.bytes);
    try std.testing.expectEqual(@as(u4, 1), message.opcode);
    try std.testing.expectEqualStrings("hello", message.bytes);
    var pong: [7]u8 = undefined;
    try std.testing.expectEqual(pong.len, try readAll(pair.server, &pong));
    try std.testing.expectEqual(@as(u8, 0x8a), pong[0]);
    try std.testing.expectEqual(@as(u8, 0x81), pong[1]);
    try std.testing.expectEqual(@as(u8, '!'), pong[6] ^ pong[2]);
}

test "idle WebSocket ping returns without waiting for terminal output" {
    var pair = try Pair.init();
    defer pair.deinit();
    try pair.server.writeAll(&.{ 0x89, 0 });
    const message = try pair.client.receive();
    defer std.testing.allocator.free(message.bytes);
    try std.testing.expectEqual(@as(u4, 9), message.opcode);
}

test "WebSocket rejects malformed, oversized and truncated frames" {
    const cases = .{
        .{ &[_]u8{ 0xc1, 0 }, error.InvalidWebSocket }, // RSV
        .{ &[_]u8{ 0x81, 0x80 }, error.InvalidWebSocket }, // server masking
        .{ &[_]u8{ 0x80, 0 }, error.InvalidWebSocket }, // continuation without start
        .{ &[_]u8{ 0x83, 0 }, error.InvalidWebSocket }, // opcode
        .{ &[_]u8{ 0x09, 0 }, error.InvalidWebSocket }, // fragmented ping
        .{ &[_]u8{ 0x81, 126, 0, 1 }, error.InvalidWebSocket }, // noncanonical length
        .{ &[_]u8{ 0x82, 127, 0x80, 0, 0, 0, 0, 0, 0, 0 }, error.RexMessageTooLarge },
        .{ &[_]u8{ 0x81, 1, 0xff }, error.InvalidWebSocket }, // UTF-8
        .{ &[_]u8{ 0x01, 0, 0x81, 0 }, error.InvalidWebSocket }, // restarted message
        .{ &[_]u8{ 0x82, 2, 1 }, error.RexDisconnected },
        .{ &[_]u8{ 0x88, 0 }, error.RexDisconnected },
    };
    inline for (cases) |case| {
        var pair = try Pair.init();
        defer pair.deinit();
        try pair.server.writeAll(case[0]);
        try std.posix.shutdown(pair.server.handle, .send);
        try std.testing.expectError(case[1], pair.client.receive());
    }
}

test "WebSocket masks client data without changing caller memory" {
    var pair = try Pair.init();
    defer pair.deinit();
    const source = "terminal input";
    try pair.client.send(1, source);
    var frame: [source.len + 6]u8 = undefined;
    try std.testing.expectEqual(frame.len, try readAll(pair.server, &frame));
    try std.testing.expectEqual(@as(u8, 0x81), frame[0]);
    try std.testing.expectEqual(@as(u8, 0x80 | source.len), frame[1]);
    for (source, 0..) |b, i| try std.testing.expectEqual(b, frame[i + 6] ^ frame[2 + i % 4]);
    pair.client.max_message = 2;
    try std.testing.expectError(error.RexMessageTooLarge, pair.client.send(1, source));
}

fn readAll(stream: std.net.Stream, dest: []u8) !usize {
    var n: usize = 0;
    while (n < dest.len) {
        const count = try stream.read(dest[n..]);
        if (count == 0) break;
        n += count;
    }
    return n;
}
