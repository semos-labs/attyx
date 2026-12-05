const std = @import("std");
const rpc = @import("client.zig");
const model = @import("layout.zig");
pub const Result = struct { request: u64, code: u8, text: []u8, err: ?anyerror = null };
pub const Jobs = struct {
    const Job = struct { request: u64, block: model.Block };
    items: [16]Job = undefined,
    count: u8 = 0,
    next_poll: i64 = 0,

    pub fn add(self: *Jobs, request: u64, block: model.Block) !void {
        if (self.count == self.items.len) return error.TooManyRexJobs;
        self.items[self.count] = .{ .request = request, .block = block };
        self.count += 1;
    }

    fn failed(self: *Jobs, a: std.mem.Allocator, index: usize, err: anyerror) !Result {
        const result = Result{ .request = self.items[index].request, .code = 1, .text = try a.alloc(u8, 0), .err = err };
        self.count -= 1;
        self.items[index] = self.items[self.count];
        return result;
    }

    pub fn poll(self: *Jobs, client: *rpc.Client, session: []const u8) !?Result {
        if (self.count == 0 or std.time.milliTimestamp() < self.next_poll) return null;
        self.next_poll = std.time.milliTimestamp() + 100;
        for (self.items[0..self.count], 0..) |job, i| {
            var process = client.blockCall(session, job.block.name(), "com.superlogical.terminal.process", struct {}{}) catch |err| {
                if (err != error.RexRequestRejected) return err;
                return try self.failed(client.connection.allocator, i, err);
            };
            defer process.deinit();
            const last = try rpc.field(try rpc.field(process.value, "payload"), "last_exit");
            if (last == .null) continue;
            const code = exitCode(try rpc.integer(last, "exit_code"));
            const text = capture(client, session, job.block.name()) catch |err| {
                if (@import("recovery.zig").retryable(err)) return err;
                return try self.failed(client.connection.allocator, i, err);
            };
            errdefer client.connection.allocator.free(text);
            var closed = try client.call("block.close", .{ .session_id = session, .block_id = job.block.name() });
            closed.deinit();
            self.count -= 1;
            self.items[i] = self.items[self.count];
            return .{ .request = job.request, .code = code, .text = text };
        }
        return null;
    }
};

// shortcut: Rex exposes terminal text, including stderr and screen edits; byte-exact stdout requires a separate capture facility.
fn capture(client: *rpc.Client, session: []const u8, block: []const u8) ![]u8 {
    const a = client.connection.allocator;
    var reply = try client.blockCall(session, block, "com.superlogical.terminal.format", .{ .format = "text", .trim = true, .unwrap = true, .max_bytes = 65536 });
    defer reply.deinit();
    const payload = try rpc.field(reply.value, "payload");
    var out: std.ArrayListUnmanaged(u8) = .{};
    errdefer out.deinit(a);
    try out.appendSlice(a, try rpc.string(payload, "content"));
    if (payload.object.get("id")) |id| {
        const total = try rpc.integer(payload, "total");
        if (total < 0 or total > 8 * 1024 * 1024) return error.RexCaptureTooLarge;
        while (out.items.len < total) {
            var chunk = try client.blockCall(session, block, "com.superlogical.terminal.blob_read", .{ .id = id, .offset = out.items.len, .max_bytes = 65536 });
            defer chunk.deinit();
            const content = try rpc.string(try rpc.field(chunk.value, "payload"), "data");
            if (content.len == 0 or content.len > @as(usize, @intCast(total)) - out.items.len) return error.InvalidRexMessage;
            try out.appendSlice(a, content);
        }
    }
    return out.toOwnedSlice(a);
}

fn exitCode(code: i64) u8 {
    return if (code >= 0 and code <= 255) @intCast(code) else 1;
}

test "remote process exit status maps abnormal termination to failure" {
    try std.testing.expectEqual(@as(u8, 0), exitCode(0));
    try std.testing.expectEqual(@as(u8, 7), exitCode(7));
    try std.testing.expectEqual(@as(u8, 1), exitCode(-1));
}

test "a closed remote command removes only its own pending job" {
    var jobs = Jobs{};
    try jobs.add(1, try model.Block.init("first"));
    try jobs.add(2, try model.Block.init("second"));
    const result = try jobs.failed(std.testing.allocator, 0, error.RexRequestRejected);
    defer std.testing.allocator.free(result.text);
    try std.testing.expectEqual(@as(u64, 1), result.request);
    try std.testing.expectEqual(error.RexRequestRejected, result.err.?);
    try std.testing.expectEqual(@as(u8, 1), jobs.count);
    try std.testing.expectEqual(@as(u64, 2), jobs.items[0].request);
}
