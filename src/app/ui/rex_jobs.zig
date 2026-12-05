const std = @import("std");
const protocol = @import("../../ipc/protocol.zig");
const Result = @import("attyx").rex_host.JobResult;

pub const Waiters = struct {
    const Entry = struct { request: u64, fd: std.posix.fd_t };
    entries: [16]?Entry = .{null} ** 16,

    pub fn slot(self: *Waiters) !usize {
        for (self.entries, 0..) |entry, i| if (entry == null) return i;
        return error.TooManyRexJobs;
    }

    pub fn finish(self: *Waiters, result: Result) void {
        for (&self.entries) |*entry| if (entry.*) |e| {
            if (e.request != result.request) continue;
            defer std.posix.close(e.fd);
            defer entry.* = null;
            if (result.err) |err| {
                var buffer: [256]u8 = undefined;
                const encoded = protocol.encodeMessage(&buffer, .err, @errorName(err)) catch return;
                protocol.writeAll(e.fd, encoded) catch {};
                return;
            }
            var header: [6]u8 = undefined;
            std.mem.writeInt(u32, header[0..4], @intCast(result.text.len + 1), .little);
            header[4] = @intFromEnum(protocol.MessageType.exit_code);
            header[5] = result.code;
            protocol.writeAll(e.fd, &header) catch return;
            protocol.writeAll(e.fd, result.text) catch return;
            return;
        };
    }

    pub fn reject(self: *Waiters, request: u64, err: anyerror) void {
        self.finish(.{ .request = request, .code = 1, .text = &.{}, .err = err });
    }

    pub fn cancel(self: *Waiters, reason: []const u8) void {
        for (&self.entries) |*entry| if (entry.*) |e| {
            defer std.posix.close(e.fd);
            defer entry.* = null;
            var buffer: [256]u8 = undefined;
            const encoded = protocol.encodeMessage(&buffer, .err, reason) catch continue;
            protocol.writeAll(e.fd, encoded) catch {};
        };
    }
};

test "remote wait errors are delivered only to the matching caller" {
    const first = try std.posix.pipe();
    const second = try std.posix.pipe();
    defer std.posix.close(first[0]);
    defer std.posix.close(second[0]);
    var waiters = Waiters{};
    waiters.entries[0] = .{ .request = 1, .fd = first[1] };
    waiters.entries[1] = .{ .request = 2, .fd = second[1] };
    defer waiters.cancel("test cleanup");
    waiters.reject(1, error.RexRequestRejected);
    try std.testing.expect(waiters.entries[0] == null);
    try std.testing.expect(waiters.entries[1] != null);
    var bytes: [256]u8 = undefined;
    const n = try std.posix.read(first[0], &bytes);
    try std.testing.expectEqual(@as(u8, @intFromEnum(protocol.MessageType.err)), bytes[4]);
    try std.testing.expectEqualStrings("RexRequestRejected", bytes[5..n]);
}
