const std = @import("std");
const Engine = @import("../term/engine.zig").Engine;
const snapshot = @import("snapshot.zig");
const rpc = @import("client.zig");

/// Per-pane stream decoder; network fragments have no semantic boundaries.
pub const Stream = struct {
    allocator: std.mem.Allocator,
    nonce: u64,
    buffer: std.ArrayListUnmanaged(u8) = .{},
    ready: bool = false,
    scanner: snapshot.Scanner = .{},
    escape: bool = false,
    apc: bool = false,
    exited: ?u8 = null,

    pub fn deinit(self: *Stream) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn push(self: *Stream, engine: *Engine, bytes: []const u8, scrollback: usize) !void {
        if (!self.ready) {
            if (bytes.len > snapshot.max_bytes - self.buffer.items.len) return error.SnapshotTooLarge;
            try self.buffer.appendSlice(self.allocator, bytes);
            const end = try self.scanner.scan(self.buffer.items) orelse return;
            const tail = try self.allocator.dupe(u8, self.buffer.items[end..]);
            defer self.allocator.free(tail);
            const restored = try snapshot.decode(self.allocator, self.buffer.items[0..end], scrollback);
            engine.deinit();
            engine.* = restored.engine;
            self.buffer.clearRetainingCapacity();
            self.ready = true;
            try self.push(engine, tail, scrollback);
            return;
        }
        for (bytes) |b| {
            if (self.apc) {
                if (self.buffer.items.len == 65536) return error.RexMessageTooLarge;
                try self.buffer.append(self.allocator, b);
                if (std.mem.endsWith(u8, self.buffer.items, "\x1b\\")) {
                    try self.control(engine, self.buffer.items[0 .. self.buffer.items.len - 2]);
                    self.buffer.clearRetainingCapacity();
                    self.apc = false;
                }
            } else if (self.escape) {
                self.escape = false;
                if (b == '_') {
                    self.apc = true;
                } else {
                    engine.feed(&.{ 0x1b, b });
                }
            } else if (b == 0x1b and engine.parser.state == .ground and engine.parser.utf8_needed == 0) {
                self.escape = true;
            } else engine.feed(&.{b});
        }
        // Rex already answered terminal queries on the server. Replaying answers
        // would send unsolicited input to the remote program.
        engine.state.response_len = 0;
    }

    fn control(self: *Stream, engine: *Engine, payload: []const u8) !void {
        if (!std.mem.startsWith(u8, payload, "rex1;")) {
            engine.feed("\x1b_");
            engine.feed(payload);
            engine.feed("\x1b\\");
            return;
        }
        const sep = std.mem.indexOfScalarPos(u8, payload, 5, ';') orelse return;
        const nonce = std.fmt.parseInt(u64, payload[5..sep], 10) catch return;
        if (nonce != self.nonce) return;
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, payload[sep + 1 ..], .{});
        defer parsed.deinit();
        const kind = try rpc.string(parsed.value, "type");
        if (std.mem.eql(u8, kind, "resize")) {
            const cols = try rpc.integer(parsed.value, "cols");
            const rows = try rpc.integer(parsed.value, "rows");
            if (cols < 1 or cols > 4096 or rows < 1 or rows > 256) return error.UnsupportedDimensions;
            try engine.state.resize(@intCast(rows), @intCast(cols));
        } else if (std.mem.eql(u8, kind, "theme")) {
            var colors = engine.state.default_theme_colors;
            if (parsed.value.object.get("foreground")) |v| colors.fg = try parseColor(v);
            if (parsed.value.object.get("background")) |v| colors.bg = try parseColor(v);
            if (parsed.value.object.get("cursor")) |v| colors.cursor = try parseColor(v);
            if (parsed.value.object.get("palette")) |entries| {
                if (entries != .array or entries.array.items.len > 256) return error.InvalidRexMessage;
                for (entries.array.items) |entry| {
                    if (entry != .string) return error.InvalidRexMessage;
                    const equals = std.mem.indexOfScalar(u8, entry.string, '=') orelse return error.InvalidRexMessage;
                    const index = std.fmt.parseInt(u8, entry.string[0..equals], 10) catch return error.InvalidRexMessage;
                    colors.palette[index] = try parseColor(.{ .string = entry.string[equals + 1 ..] });
                }
            }
            engine.state.theme_colors = colors;
            engine.state.use_terminal_colors = true;
            engine.state.dirty.markAll(engine.state.ring.screen_rows);
        } else if (std.mem.eql(u8, kind, "child_exited")) {
            const code = try rpc.integer(parsed.value, "exit_code");
            if (code < 0 or code > 255) return error.InvalidRexMessage;
            self.exited = @intCast(code);
        }
    }
};

test "stream authenticates Rex APCs and preserves split escape sequences" {
    var engine = try Engine.init(std.testing.allocator, 3, 4, 10);
    defer engine.deinit();
    var stream = Stream{ .allocator = std.testing.allocator, .nonce = 42, .ready = true };
    defer stream.deinit();
    const bytes = "ok\x1b_rex1;41;{\"type\":\"resize\",\"cols\":9,\"rows\":9}\x1b\\\x1b_rex1;42;{\"type\":\"resize\",\"cols\":8,\"rows\":4}\x1b\\";
    for (bytes) |b| try stream.push(&engine, &.{b}, 10);
    try std.testing.expectEqual(@as(usize, 8), engine.state.ring.cols);
    try std.testing.expectEqual(@as(usize, 4), engine.state.ring.screen_rows);
    try std.testing.expectEqual(@as(u21, 'o'), engine.state.ring.getScreenCell(0, 0).char);
}

fn parseColor(value: std.json.Value) !@import("../term/grid.zig").Color.Rgb {
    if (value != .string) return error.InvalidRexMessage;
    const hex = if (std.mem.startsWith(u8, value.string, "#")) value.string[1..] else value.string;
    if (hex.len != 6) return error.InvalidRexMessage;
    const n = std.fmt.parseInt(u24, hex, 16) catch return error.InvalidRexMessage;
    return .{ .r = @truncate(n >> 16), .g = @truncate(n >> 8), .b = @truncate(n) };
}

test "Rex theme messages replace colors and queries never send duplicate replies" {
    var engine = try Engine.init(std.testing.allocator, 2, 8, 10);
    defer engine.deinit();
    var stream = Stream{ .allocator = std.testing.allocator, .nonce = 42, .ready = true };
    defer stream.deinit();
    try stream.push(&engine, "\x1b_rex1;42;{\"type\":\"theme\",\"foreground\":\"#123456\",\"palette\":[\"200=abcdef\"]}\x1b\\\x1b[6n", 10);
    try std.testing.expectEqual(@as(u8, 0x12), engine.state.theme_colors.fg.r);
    try std.testing.expectEqual(@as(u8, 0xab), engine.state.theme_colors.palette[200].?.r);
    try std.testing.expectEqual(@as(usize, 0), engine.state.response_len);
    try stream.push(&engine, "\x1b_rex1;42;{\"type\":\"theme\"}\x1b\\", 10);
    try std.testing.expect(engine.state.theme_colors.palette[200] == null);
}
