//! Bounded WebSocket transport for Rex over a Unix socket or an SSH tunnel.
const std = @import("std");
const posix = std.posix;

pub const Message = struct {
    opcode: u4,
    bytes: []u8,
};

pub const Connection = struct {
    stream: std.net.Stream,
    allocator: std.mem.Allocator,
    close_code: ?u16 = null,
    max_message: usize = 1024 * 1024,

    pub fn open(a: std.mem.Allocator, socket: []const u8, path: []const u8, protocol: []const u8) !Connection {
        var self = Connection{ .stream = try std.net.connectUnixSocket(socket), .allocator = a };
        errdefer self.close();
        var nonce: [16]u8 = undefined;
        std.crypto.random.bytes(&nonce);
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &nonce);
        const request = try std.fmt.allocPrint(a, "GET {s} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Protocol: {s}\r\n\r\n", .{ path, key, protocol });
        defer a.free(request);
        try self.writeAll(request);
        // Read exactly through the upgrade; the first frame may follow immediately.
        var header: [8192]u8 = undefined;
        var len: usize = 0;
        while (len < header.len) {
            try self.readExact(header[len..][0..1]);
            len += 1;
            if (std.mem.endsWith(u8, header[0..len], "\r\n\r\n")) break;
        }
        try validateUpgrade(header[0..len], key, protocol);
        return self;
    }

    pub fn close(self: *Connection) void {
        self.stream.close();
    }

    fn wait(self: *Connection, events: i16) !void {
        var fds = [_]posix.pollfd{.{ .fd = self.stream.handle, .events = events, .revents = 0 }};
        if (try posix.poll(&fds, 5000) == 0) return error.RexTimeout;
        if (fds[0].revents & (posix.POLL.ERR | posix.POLL.NVAL) != 0) return error.RexDisconnected;
    }

    fn readExact(self: *Connection, dest: []u8) !void {
        var offset: usize = 0;
        while (offset < dest.len) {
            try self.wait(posix.POLL.IN);
            const n = try self.stream.read(dest[offset..]);
            if (n == 0) return error.RexDisconnected;
            offset += n;
        }
    }

    fn writeAll(self: *Connection, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.wait(posix.POLL.OUT);
            const n = try self.stream.write(bytes[offset..]);
            if (n == 0) return error.RexDisconnected;
            offset += n;
        }
    }

    pub fn send(self: *Connection, opcode: u4, bytes: []const u8) !void {
        if (bytes.len > self.max_message or (opcode >= 8 and bytes.len > 125)) return error.RexMessageTooLarge;
        var header: [14]u8 = undefined;
        header[0] = 0x80 | @as(u8, opcode);
        var n: usize = 2;
        if (bytes.len < 126) {
            header[1] = 0x80 | @as(u8, @intCast(bytes.len));
        } else if (bytes.len <= 65535) {
            header[1] = 0xfe;
            std.mem.writeInt(u16, header[2..4], @intCast(bytes.len), .big);
            n = 4;
        } else {
            header[1] = 0xff;
            std.mem.writeInt(u64, header[2..10], bytes.len, .big);
            n = 10;
        }
        var mask: [4]u8 = undefined;
        std.crypto.random.bytes(&mask);
        @memcpy(header[n..][0..4], &mask);
        try self.writeAll(header[0 .. n + 4]);
        var chunk: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const len = @min(chunk.len, bytes.len - offset);
            for (0..len) |i| chunk[i] = bytes[offset + i] ^ mask[(offset + i) % 4];
            try self.writeAll(chunk[0..len]);
            offset += len;
        }
    }

    pub fn receive(self: *Connection) !Message {
        var result: std.ArrayListUnmanaged(u8) = .{};
        errdefer result.deinit(self.allocator);
        var message_opcode: ?u4 = null;
        while (true) {
            var header: [2]u8 = undefined;
            try self.readExact(&header);
            const opcode: u4 = @truncate(header[0]);
            const final = header[0] & 0x80 != 0;
            if (header[0] & 0x70 != 0 or header[1] & 0x80 != 0) return error.InvalidWebSocket;
            var len: u64 = header[1] & 0x7f;
            if (len == 126) {
                var ext: [2]u8 = undefined;
                try self.readExact(&ext);
                len = std.mem.readInt(u16, &ext, .big);
                if (len < 126) return error.InvalidWebSocket;
            } else if (len == 127) {
                var ext: [8]u8 = undefined;
                try self.readExact(&ext);
                len = std.mem.readInt(u64, &ext, .big);
                if (len <= 65535) return error.InvalidWebSocket;
            }
            if (opcode >= 8) {
                if (!final or len > 125 or (opcode != 8 and opcode != 9 and opcode != 10)) return error.InvalidWebSocket;
                var control: [125]u8 = undefined;
                try self.readExact(control[0..@intCast(len)]);
                if (opcode == 8) {
                    if (len == 1) return error.InvalidWebSocket;
                    self.close_code = if (len >= 2) std.mem.readInt(u16, control[0..2], .big) else null;
                    return error.RexDisconnected;
                }
                if (opcode == 9) try self.send(10, control[0..@intCast(len)]);
                if (message_opcode == null) return .{ .opcode = opcode, .bytes = try self.allocator.dupe(u8, control[0..@intCast(len)]) };
                continue;
            }
            if (len > self.max_message - result.items.len) return error.RexMessageTooLarge;
            if (opcode == 0) {
                if (message_opcode == null) return error.InvalidWebSocket;
            } else if ((opcode == 1 or opcode == 2) and message_opcode == null) {
                message_opcode = opcode;
            } else return error.InvalidWebSocket;
            const old_len = result.items.len;
            try result.resize(self.allocator, old_len + @as(usize, @intCast(len)));
            try self.readExact(result.items[old_len..]);
            if (final) {
                if (message_opcode.? == 1 and !std.unicode.utf8ValidateSlice(result.items)) return error.InvalidWebSocket;
                return .{ .opcode = message_opcode.?, .bytes = try result.toOwnedSlice(self.allocator) };
            }
        }
    }
};

fn validateUpgrade(header: []const u8, key: []const u8, protocol: []const u8) !void {
    if (!std.mem.endsWith(u8, header, "\r\n\r\n")) return error.InvalidWebSocket;
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    const status = lines.next() orelse return error.InvalidWebSocket;
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 101 ")) return error.RexUpgradeRejected;
    var hash = std.crypto.hash.Sha1.init(.{});
    hash.update(key);
    hash.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    hash.final(&digest);
    var encoded: [28]u8 = undefined;
    const expected = std.base64.standard.Encoder.encode(&encoded, &digest);
    var accepted = false;
    var negotiated = false;
    var upgrade = false;
    var connection = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidWebSocket;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Accept")) accepted = std.mem.eql(u8, value, expected);
        if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Protocol")) negotiated = std.mem.eql(u8, value, protocol);
        if (std.ascii.eqlIgnoreCase(name, "Upgrade")) upgrade = std.ascii.eqlIgnoreCase(value, "websocket");
        if (std.ascii.eqlIgnoreCase(name, "Connection")) {
            var tokens = std.mem.splitScalar(u8, value, ',');
            while (tokens.next()) |token| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "upgrade")) connection = true;
            }
        }
        if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Extensions")) return error.InvalidWebSocket;
    }
    if (!accepted or !negotiated or !upgrade or !connection) return error.InvalidWebSocket;
}

test "upgrade verifies server challenge and exact Rex subprotocol" {
    const h = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: rex.control.v1\r\n\r\n";
    try validateUpgrade(h, "dGhlIHNhbXBsZSBub25jZQ==", "rex.control.v1");
    try std.testing.expectError(error.InvalidWebSocket, validateUpgrade(h, "bad", "rex.control.v1"));
    try std.testing.expectError(error.InvalidWebSocket, validateUpgrade(h, "dGhlIHNhbXBsZSBub25jZQ==", "rex.data.terminal.v1"));
}
