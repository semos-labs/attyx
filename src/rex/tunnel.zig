const std = @import("std");

/// OpenSSH supplies authentication, host verification and transport encryption.
/// An explicit remote socket avoids executing a remote shell to discover one.
pub const Tunnel = struct {
    child: std.process.Child,
    directory: []u8,
    socket: []u8,
    allocator: std.mem.Allocator,

    pub fn open(a: std.mem.Allocator, endpoint: []const u8, auth: ?*@import("auth.zig").Auth) !Tunnel {
        const target = try parse(endpoint);
        var random: [12]u8 = undefined;
        std.crypto.random.bytes(&random);
        const directory = try std.fmt.allocPrint(a, "/tmp/attyx-rex-{s}", .{std.fmt.bytesToHex(random, .lower)});
        errdefer a.free(directory);
        try std.posix.mkdir(directory, 0o700);
        errdefer std.fs.deleteDirAbsolute(directory) catch {};
        const socket = try std.fmt.allocPrint(a, "{s}/socket", .{directory});
        errdefer a.free(socket);
        const forwarding = try std.fmt.allocPrint(a, "{s}:{s}", .{ socket, target.socket });
        defer a.free(forwarding);
        const auth_path = try std.fmt.allocPrint(a, "{s}/auth", .{directory});
        defer a.free(auth_path);
        var address = try std.net.Address.initUnix(auth_path);
        var listener = try address.listen(.{});
        defer listener.deinit();
        defer std.fs.deleteFileAbsolute(auth_path) catch {};
        var env = try std.process.getEnvMap(a);
        defer env.deinit();
        const executable = try std.fs.selfExePathAlloc(a);
        defer a.free(executable);
        try env.put("SSH_ASKPASS", executable);
        try env.put("SSH_ASKPASS_REQUIRE", "force");
        try env.put("ATTYX_REX_ASKPASS_SOCKET", auth_path);
        const argv = [_][]const u8{ "ssh", "-N", "-o", if (auth != null) "BatchMode=no" else "BatchMode=yes", "-o", if (auth != null) "StrictHostKeyChecking=ask" else "StrictHostKeyChecking=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=5", "-o", "NumberOfPasswordPrompts=3", "-L", forwarding, "--", target.host };
        var child = std.process.Child.init(&argv, a);
        child.env_map = &env;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();
        errdefer {
            _ = child.kill() catch {};
        }
        var prompted = false;
        var deadline = std.time.milliTimestamp() + 10_000;
        while (std.time.milliTimestamp() < deadline) {
            if (auth) |broker| if (broker.isStopped()) return error.RexAuthenticationCancelled;
            if (std.fs.accessAbsolute(socket, .{})) |_| {
                return .{ .child = child, .directory = directory, .socket = socket, .allocator = a };
            } else |_| {}
            var fds = [_]std.posix.pollfd{.{ .fd = listener.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 50) > 0) {
                prompted = true;
                const accepted = try listener.accept();
                if (auth) |broker| try broker.serve(accepted.stream) else accepted.stream.close();
                deadline = std.time.milliTimestamp() + 10_000;
            }
        }
        return if (prompted) error.RexSshAuthenticationFailed else error.RexSshFailed;
    }

    pub fn deinit(self: *Tunnel) void {
        _ = self.child.kill() catch {};
        std.fs.deleteFileAbsolute(self.socket) catch {};
        std.fs.deleteDirAbsolute(self.directory) catch {};
        self.allocator.free(self.socket);
        self.allocator.free(self.directory);
    }
};

pub fn parse(endpoint: []const u8) !struct { host: []const u8, socket: []const u8 } {
    if (!std.mem.startsWith(u8, endpoint, "ssh://")) return error.InvalidRexEndpoint;
    const path = std.mem.indexOfScalarPos(u8, endpoint, 6, '/') orelse return error.RexSocketRequired;
    const host = endpoint[6..path];
    const socket = endpoint[path..];
    if (host.len == 0 or host[0] == '-' or socket.len < 2 or socket.len > 103) return error.InvalidRexEndpoint;
    for (host) |b| if (!std.ascii.isAlphanumeric(b) and b != '.' and b != '-' and b != '_' and b != '@') return error.InvalidRexEndpoint;
    for (socket) |b| if (b < 32 or b == 127 or b == ':') return error.InvalidRexEndpoint;
    return .{ .host = host, .socket = socket };
}

test "SSH endpoints require an explicit socket and reject option injection" {
    const target = try parse("ssh://user@build/run/user/1000/rex.sock");
    try std.testing.expectEqualStrings("user@build", target.host);
    try std.testing.expectEqualStrings("/run/user/1000/rex.sock", target.socket);
    try std.testing.expectError(error.InvalidRexEndpoint, parse("ssh://-oProxyCommand=x/sock"));
    try std.testing.expectError(error.InvalidRexEndpoint, parse("ssh://user@host:22/sock"));
    try std.testing.expectError(error.RexSocketRequired, parse("ssh://build"));
}
