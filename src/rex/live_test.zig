const std = @import("std");
const rpc = @import("client.zig");
const snapshot = @import("snapshot.zig");

// Opt-in only: this test creates and destroys its own session on an isolated server.
test "live Rex control, input, snapshot and data reconnect" {
    const a = std.testing.allocator;
    const socket = std.process.getEnvVarOwned(a, "ATTYX_REX_TEST_SOCKET") catch return error.SkipZigTest;
    defer a.free(socket);
    var client = try rpc.Client.connect(a, socket);
    defer client.deinit();
    var created = try client.call("session.create", .{
        .label = "attyx-conformance",
        .initial_windows = .{.{ .layout = .{ .block = .{ .flavor = "com.superlogical.terminal.shell" } } }},
    });
    defer created.deinit();
    const payload = try rpc.field(created.value, "payload");
    const session = try rpc.string(payload, "session_id");
    defer {
        var closed = client.call("session.destroy", .{ .session_id = session }) catch unreachable;
        closed.deinit();
    }
    const windows = try rpc.field(payload, "initial_windows");
    const blocks = try rpc.field(windows.array.items[0], "block_ids");
    const block = blocks.array.items[0].string;
    var attached = try client.call("session.attach", .{ .session_id = session });
    attached.deinit();
    var sized = try client.blockCall(session, block, "com.superlogical.terminal.resize", .{ .columns = 80, .rows = 24 });
    sized.deinit();
    var written = try client.blockCall(session, block, "com.superlogical.terminal.write", .{ .data = "printf '\\033[2J\\033[HATTYX_REX_OK\\n'\n" });
    written.deinit();
    var found = false;
    for (0..50) |_| {
        var formatted = try client.blockCall(session, block, "com.superlogical.terminal.format", .{ .trim = true });
        defer formatted.deinit();
        const content = try rpc.string(try rpc.field(formatted.value, "payload"), "content");
        if (std.mem.indexOf(u8, content, "ATTYX_REX_OK") != null) {
            found = true;
            break;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    try std.testing.expect(found);
    var data = try rpc.Data.connect(&client, socket, session, block);
    defer data.connection.close();
    var buffer: std.ArrayListUnmanaged(u8) = .{};
    defer buffer.deinit(a);
    while (try snapshot.completeLength(buffer.items) == null) {
        const bytes = try data.receive();
        defer a.free(bytes);
        if (bytes.len > snapshot.max_bytes - buffer.items.len) return error.SnapshotTooLarge;
        try buffer.appendSlice(a, bytes);
        data.offset += bytes.len;
    }
    var restored = try snapshot.decode(a, buffer.items, 1000);
    defer restored.engine.deinit();
    try std.testing.expectEqual(@as(usize, 80), restored.engine.state.ring.cols);
    try std.testing.expectEqual(@as(usize, 24), restored.engine.state.ring.screen_rows);
    try data.reconnect(socket);
    var resumed_write = try client.blockCall(session, block, "com.superlogical.terminal.write", .{ .data = "printf 'RESUMED\\n'\n" });
    resumed_write.deinit();
    var resumed = false;
    for (0..10) |_| {
        const bytes = try data.receive();
        defer a.free(bytes);
        if (bytes.len > 0) {
            resumed = true;
            break;
        }
    }
    try std.testing.expect(resumed);
}
