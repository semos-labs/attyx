const std = @import("std");
const ws = @import("websocket.zig");

/// Control connection owned by one worker. JSON replies own all their strings.
pub const Client = struct {
    connection: ws.Connection,
    serial: u64 = 0,
    sequence: i64 = 0,
    events: std.ArrayListUnmanaged(std.json.Parsed(std.json.Value)) = .{},

    pub fn connect(a: std.mem.Allocator, socket: []const u8) !Client {
        var self = Client{ .connection = try ws.Connection.open(a, socket, "/api/control", "rex.control.v1") };
        errdefer self.deinit();
        const platform = if (@import("builtin").os.tag == .macos) "macos" else "linux";
        const hello = try std.json.Stringify.valueAlloc(a, .{
            .type = "hello",
            .api_revision = 31,
            .api_min_revision = 31,
            .client = .{ .kind = "app", .platform = platform, .name = "Attyx" },
        }, .{});
        defer a.free(hello);
        try self.connection.send(1, hello);
        var welcome = try self.receive();
        defer welcome.deinit();
        const value = welcome.value;
        if (!std.mem.eql(u8, try string(value, "type"), "welcome") or
            !std.mem.eql(u8, try string(value, "protocol"), "rex.control.v1") or
            try integer(value, "api_revision") != 31) return error.UnsupportedRexVersion;
        const limits = try field(value, "limits");
        const limit = try integer(limits, "max_message_bytes");
        if (limit < 65536) return error.InvalidRexMessage;
        self.connection.max_message = @intCast(@min(limit, 1024 * 1024));
        return self;
    }

    pub fn deinit(self: *Client) void {
        for (self.events.items) |*event| event.deinit();
        self.events.deinit(self.connection.allocator);
        self.connection.send(8, &.{ 3, 232 }) catch {};
        self.connection.close();
    }

    fn receive(self: *Client) !std.json.Parsed(std.json.Value) {
        while (true) if (try self.receiveEvent()) |message| return message;
    }

    pub fn receiveEvent(self: *Client) !?std.json.Parsed(std.json.Value) {
        const message = try self.connection.receive();
        defer self.connection.allocator.free(message.bytes);
        if (message.opcode == 9 or message.opcode == 10) return null;
        if (message.opcode != 1) return error.InvalidRexMessage;
        var parsed = try std.json.parseFromSlice(std.json.Value, self.connection.allocator, message.bytes, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        if (std.mem.eql(u8, try string(parsed.value, "type"), "event")) {
            const seq = try integer(parsed.value, "seq");
            if (seq != self.sequence + 1) return error.RexEventGap;
            self.sequence = seq;
        }
        return parsed;
    }

    pub fn call(self: *Client, method: []const u8, payload: anytype) !std.json.Parsed(std.json.Value) {
        const a = self.connection.allocator;
        self.serial = std.math.add(u64, self.serial, 1) catch return error.RequestIdExhausted;
        var id_buf: [20]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "{d}", .{self.serial});
        const request = try std.json.Stringify.valueAlloc(a, .{ .type = "request", .id = id, .method = method, .payload = payload }, .{});
        defer a.free(request);
        try self.connection.send(1, request);
        while (true) {
            var reply = try self.receive();
            errdefer reply.deinit();
            const kind = try string(reply.value, "type");
            if (std.mem.eql(u8, kind, "response")) {
                if (!std.mem.eql(u8, try string(reply.value, "id"), id)) return error.InvalidRexMessage;
                if (reply.value.object.get("error")) |err| {
                    if (err != .null) return error.RexRequestRejected;
                }
                _ = try field(reply.value, "payload");
                return reply;
            }
            if (std.mem.eql(u8, kind, "event")) {
                if (self.events.items.len >= 1024) return error.RexEventOverflow;
                try self.events.append(a, reply);
            } else reply.deinit();
        }
    }

    pub fn blockCall(self: *Client, session: []const u8, block: []const u8, method: []const u8, args: anytype) !std.json.Parsed(std.json.Value) {
        return self.call(method, .{ .session_id = session, .block_id = block, .args = args });
    }
};

pub fn field(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidRexMessage;
    return value.object.get(name) orelse error.InvalidRexMessage;
}

pub fn string(value: std.json.Value, name: []const u8) ![]const u8 {
    const result = try field(value, name);
    return if (result == .string) result.string else error.InvalidRexMessage;
}

pub fn integer(value: std.json.Value, name: []const u8) !i64 {
    const result = try field(value, name);
    return if (result == .integer) result.integer else error.InvalidRexMessage;
}

pub const Data = struct {
    connection: ws.Connection,
    token: [16]u8,
    nonce: u64,
    retention_ms: u32,
    offset: u64 = 0,

    pub fn connect(client: *Client, socket: []const u8, session: []const u8, block: []const u8) !Data {
        var reply = try client.call("data.connect", .{ .session_id = session, .block_id = block, .data_ref_id = "terminal", .subprotocol = "rex.data.terminal.v1" });
        defer reply.deinit();
        const ticket = try string(try field(reply.value, "payload"), "ticket");
        var hello: [17]u8 = undefined;
        hello[0] = 1;
        if (ticket.len != 22) return error.InvalidRexMessage;
        try std.base64.url_safe_no_pad.Decoder.decode(hello[1..17], ticket);
        var connection = try ws.Connection.open(client.connection.allocator, socket, "/api/data", "rex.data.terminal.v1");
        errdefer connection.close();
        try connection.send(2, &hello);
        return welcome(connection);
    }

    fn welcome(connection: ws.Connection) !Data {
        var conn = connection;
        const message = try conn.receive();
        defer conn.allocator.free(message.bytes);
        if (message.opcode != 2) return error.InvalidRexMessage;
        const bytes = message.bytes;
        if (bytes.len == 2 and bytes[0] == 0x82) return error.RexDataRejected;
        if (bytes.len != 32 or bytes[0] != 0x81 or !std.mem.eql(u8, bytes[17..20], &.{ 0, 0, 0 })) return error.InvalidRexMessage;
        const nonce = std.mem.readInt(u64, bytes[24..32], .little);
        if (nonce == 0) return error.InvalidRexMessage;
        return .{ .connection = conn, .token = bytes[1..17].*, .nonce = nonce, .retention_ms = std.mem.readInt(u32, bytes[20..24], .little) };
    }

    /// Caller counts bytes only after accepting them into its stream decoder.
    pub fn receive(self: *Data) ![]u8 {
        const message = try self.connection.receive();
        if (message.opcode == 9 or message.opcode == 10) {
            defer self.connection.allocator.free(message.bytes);
            return self.connection.allocator.alloc(u8, 0);
        }
        errdefer self.connection.allocator.free(message.bytes);
        if (message.opcode != 2 or message.bytes.len == 0 or message.bytes.len > 65536) return error.InvalidRexMessage;
        return message.bytes;
    }

    pub fn reconnect(self: *Data, socket: []const u8) !void {
        var connection = try ws.Connection.open(self.connection.allocator, socket, "/api/data", "rex.data.terminal.v1");
        errdefer connection.close();
        var request: [25]u8 = undefined;
        request[0] = 2;
        @memcpy(request[1..17], &self.token);
        std.mem.writeInt(u64, request[17..25], self.offset, .little);
        try connection.send(2, &request);
        var next = try welcome(connection);
        if (next.nonce != self.nonce) return error.InvalidRexMessage;
        next.offset = self.offset;
        self.connection.close();
        self.* = next;
    }
};

test "JSON fields reject malformed server values" {
    var value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"n\":2,\"s\":\"ok\"}", .{});
    defer value.deinit();
    try std.testing.expectEqualStrings("ok", try string(value.value, "s"));
    try std.testing.expectError(error.InvalidRexMessage, string(value.value, "n"));
    try std.testing.expectError(error.InvalidRexMessage, integer(value.value, "s"));
    try std.testing.expectError(error.InvalidRexMessage, field(value.value, "missing"));
}
