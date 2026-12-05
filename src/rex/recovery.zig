const std = @import("std");

pub fn retryable(err: anyerror) bool {
    return switch (err) {
        error.RexDisconnected,
        error.RexEventGap,
        error.RexTimeout,
        error.ConnectionRefused,
        error.FileNotFound,
        error.SocketNotConnected,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.RexSshFailed,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.EndOfStream,
        => true,
        else => false,
    };
}

pub fn delay(attempt: u32) u64 {
    return @min(15_000, @as(u64, 500) << @as(u6, @intCast(@min(attempt -| 1, 5))));
}

test "Rex recovery retries transport faults but never protocol or authentication failures" {
    try std.testing.expect(retryable(error.RexDisconnected));
    try std.testing.expect(retryable(error.RexSshFailed));
    try std.testing.expect(!retryable(error.InvalidSnapshot));
    try std.testing.expect(!retryable(error.RexAuthenticationCancelled));
    try std.testing.expect(!retryable(error.RexSshAuthenticationFailed));
    try std.testing.expectEqual(@as(u64, 500), delay(1));
    try std.testing.expectEqual(@as(u64, 1000), delay(2));
    try std.testing.expectEqual(@as(u64, 15000), delay(100));
}
