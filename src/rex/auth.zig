const std = @import("std");
const posix = std.posix;

pub const Prompt = struct {
    id: u64,
    text: [2048]u8 = undefined,
    len: u16,
    confirm: bool,
    pub fn message(self: *const Prompt) []const u8 {
        return self.text[0..self.len];
    }
};

/// Only transient answers live here. Never serialize this state or log its bytes.
pub const Auth = struct {
    mutex: std.Thread.Mutex = .{},
    pending: ?Prompt = null,
    sequence: u64 = 0,
    answer: [1024]u8 = .{0} ** 1024,
    answer_len: usize = 0,
    answered: bool = false,
    cancelled: bool = false,
    stopped: bool = false,

    pub fn peek(self: *Auth) ?Prompt {
        self.mutex.lock();
        defer self.mutex.unlock();
        return if (self.answered or self.stopped) null else self.pending;
    }
    pub fn respond(self: *Auth, id: u64, answer: ?[]const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.pending == null or self.pending.?.id != id or self.answered) return error.StaleRexAuthentication;
        if (answer) |bytes| {
            if (bytes.len > self.answer.len or std.mem.indexOfAny(u8, bytes, "\x00\r\n") != null) return error.InvalidRexAuthentication;
            @memcpy(self.answer[0..bytes.len], bytes);
            self.answer_len = bytes.len;
        } else self.cancelled = true;
        self.answered = true;
    }
    pub fn stop(self: *Auth) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stopped = true;
    }
    pub fn isStopped(self: *Auth) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.stopped;
    }
    fn clear(self: *Auth) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.crypto.secureZero(u8, &self.answer);
        self.answer_len = 0;
        self.pending = null;
        self.answered = false;
        self.cancelled = false;
    }
    pub fn serve(self: *Auth, stream: std.net.Stream) !void {
        defer stream.close();
        defer self.clear();
        var header: [5]u8 = undefined;
        try readExact(stream, &header);
        const len = std.mem.readInt(u32, header[0..4], .little);
        if (len == 0 or len > 2048 or header[4] > 1) return error.InvalidRexAuthentication;
        var prompt = Prompt{ .id = 0, .len = @intCast(len), .confirm = header[4] == 1 };
        try readExact(stream, prompt.text[0..len]);
        if (!std.unicode.utf8ValidateSlice(prompt.message())) return error.InvalidRexAuthentication;
        self.mutex.lock();
        self.sequence +%= 1;
        prompt.id = self.sequence;
        self.pending = prompt;
        self.mutex.unlock();
        const deadline = std.time.milliTimestamp() + 120_000;
        while (std.time.milliTimestamp() < deadline) {
            self.mutex.lock();
            if (self.stopped or self.cancelled) {
                self.mutex.unlock();
                return error.RexAuthenticationCancelled;
            }
            if (self.answered) {
                defer self.mutex.unlock();
                try stream.writeAll(self.answer[0..self.answer_len]);
                try stream.writeAll("\n");
                return;
            }
            self.mutex.unlock();
            std.Thread.sleep(20 * std.time.ns_per_ms);
        }
        return error.RexAuthenticationTimeout;
    }
};

fn readExact(stream: std.net.Stream, bytes: []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 5000) == 0) return error.RexAuthenticationTimeout;
        const n = try stream.read(bytes[offset..]);
        if (n == 0) return error.RexAuthenticationCancelled;
        offset += n;
    }
}

/// Invoked only as OpenSSH's askpass helper, before normal app initialization.
pub fn helper(socket: []const u8, prompt: []const u8, confirm: bool) !void {
    if (prompt.len == 0 or prompt.len > 2048) return error.InvalidRexAuthentication;
    const stream = try std.net.connectUnixSocket(socket);
    defer stream.close();
    var header: [5]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(prompt.len), .little);
    header[4] = @intFromBool(confirm);
    try stream.writeAll(&header);
    try stream.writeAll(prompt);
    var answer: [1025]u8 = undefined;
    defer std.crypto.secureZero(u8, &answer);
    var len: usize = 0;
    while (len < answer.len) {
        var fds = [_]posix.pollfd{.{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 125_000) == 0) return error.RexAuthenticationTimeout;
        const n = try stream.read(answer[len..]);
        if (n == 0) break;
        len += n;
    }
    if (len == 0 or answer[len - 1] != '\n') return error.RexAuthenticationCancelled;
    try std.fs.File.stdout().writeAll(answer[0..len]);
}

test "Rex authentication validates response identity and clears secrets" {
    var auth = Auth{};
    auth.pending = .{ .id = 4, .len = 0, .confirm = false };
    try std.testing.expectError(error.StaleRexAuthentication, auth.respond(3, "secret"));
    try std.testing.expectError(error.InvalidRexAuthentication, auth.respond(4, "bad\nanswer"));
    try auth.respond(4, "secret");
    try std.testing.expectEqualStrings("secret", auth.answer[0..auth.answer_len]);
    try std.testing.expectError(error.StaleRexAuthentication, auth.respond(4, "twice"));
    auth.clear();
    try std.testing.expect(auth.peek() == null);
    try std.testing.expectEqualSlices(u8, &(.{0} ** 1024), &auth.answer);
}
