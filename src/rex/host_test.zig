const std = @import("std");
const rpc = @import("client.zig");
const Host = @import("host.zig").Host;
const Engine = @import("../term/engine.zig").Engine;
const Stream = @import("stream.zig").Stream;

const Probe = struct {
    host: *Host,
    engine: Engine,
    stream: ?Stream = null,
    epoch: u64 = 0,
    request: u64 = 0,
    panes: u8 = 0,
    tabs: u8 = 0,
    model: @import("layout.zig").View = .{},

    fn deinit(self: *Probe) void {
        if (self.stream) |*s| s.deinit();
        self.engine.deinit();
        self.host.deinit();
    }

    fn wait(self: *Probe, panes: u8, tabs: u8, text: ?[]const u8) !void {
        for (0..1000) |_| {
            while (self.host.nextEvent()) |event| {
                defer self.host.freeEvent(event);
                switch (event) {
                    .failure => |err| return err,
                    .view => |view| {
                        if (view.request != self.request) continue;
                        if (self.stream) |*s| s.deinit();
                        self.stream = null;
                        self.epoch = view.epoch;
                        self.model = view.model;
                        self.panes = view.model.count;
                        self.tabs = view.model.layout.tab_count;
                    },
                    .output => |out| {
                        if (out.epoch != self.epoch or out.pane != 1) continue;
                        if (self.stream == null) self.stream = .{ .allocator = std.testing.allocator, .nonce = out.nonce };
                        try self.stream.?.push(&self.engine, out.bytes, 100);
                    },
                    else => {},
                }
            }
            if (self.panes == panes and self.tabs == tabs and (panes == 0 or (self.stream != null and self.stream.?.ready))) {
                if (text) |needle| {
                    if (contains(&self.engine, needle)) return;
                } else return;
            }
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        return error.RexTestTimeout;
    }
};

fn contains(engine: *Engine, needle: []const u8) bool {
    const ring = &engine.state.ring;
    for (0..ring.screen_rows) |row| {
        var line: [4096]u8 = undefined;
        for (0..ring.cols) |col| line[col] = std.math.cast(u8, ring.getScreenCell(row, col).char) orelse '?';
        if (std.mem.indexOf(u8, line[0..ring.cols], needle) != null) return true;
    }
    return false;
}

test "live worker discovers sessions, restores native streams, mutates tabs and follows external layouts" {
    const a = std.testing.allocator;
    const socket = std.process.getEnvVarOwned(a, "ATTYX_REX_TEST_SOCKET") catch return error.SkipZigTest;
    defer a.free(socket);
    var client = try rpc.Client.connect(a, socket);
    defer client.deinit();
    var created = try client.call("session.create", .{ .label = "attyx-worker-test", .initial_windows = .{.{ .layout = .{ .block = .{ .flavor = "com.superlogical.terminal.shell" } } }} });
    defer created.deinit();
    const session = try rpc.string(try rpc.field(created.value, "payload"), "session_id");
    defer {
        var closed = client.call("session.destroy", .{ .session_id = session }) catch unreachable;
        closed.deinit();
    }
    const endpoint = std.process.getEnvVarOwned(a, "ATTYX_REX_TEST_ENDPOINT") catch try a.dupe(u8, socket);
    defer a.free(endpoint);
    var probe = Probe{ .host = try Host.start(a, endpoint), .engine = try Engine.init(a, 2, 2, 100) };
    defer probe.deinit();
    var index: ?u8 = null;
    for (0..500) |_| {
        var sessions: [32]@import("host.zig").Session = undefined;
        const count = probe.host.copySessions(&sessions);
        for (sessions[0..count], 0..) |entry, i| if (std.mem.eql(u8, entry.id.name(), session)) {
            index = @intCast(i);
            break;
        };
        if (index != null) break;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(index != null);
    probe.request = try probe.host.attach(session);
    try probe.wait(1, 1, null);
    try probe.host.resize(probe.epoch, 1, 24, 80);
    // Split the marker in the shell command so echoed input cannot satisfy it.
    try probe.host.input(probe.epoch, 1, "printf '\\033[2J\\033[HWORKER_%s\\n' NATIVE_OK\n");
    try probe.wait(1, 1, "WORKER_NATIVE_OK");
    const stale_epoch = probe.epoch;
    try probe.host.operate(probe.epoch, 1, 0, .split_vertical);
    try probe.wait(2, 1, null);
    try probe.host.input(stale_epoch, 1, "echo WRONG_SESSION\n");
    // The server must retain nested, non-integer-percent proportions after
    // unrelated view updates and a fresh attach.
    try probe.host.operate(probe.epoch, 2, 0, .split_horizontal);
    try probe.wait(3, 1, null);
    const stale_resize_epoch = probe.epoch;
    try probe.host.resizeSplit(probe.epoch, .{ .before = 2, .after = 3, .direction = .vertical, .ratio = 0.3712 });
    probe.panes = 0;
    try probe.wait(3, 1, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3712), probe.model.layout.tabs[0].nodes[2].ratio, 0.00001);
    try probe.host.resizeSplit(stale_resize_epoch, .{ .before = 1, .after = 2, .direction = .horizontal, .ratio = 0.1 });
    try probe.host.resizeSplit(probe.epoch, .{ .before = 1, .after = 2, .direction = .horizontal, .ratio = 0.6723 });
    probe.panes = 0;
    try probe.wait(3, 1, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6723), probe.model.layout.tabs[0].nodes[0].ratio, 0.00001);
    try probe.host.detach();
    probe.request = try probe.host.attach(session);
    probe.panes = 0;
    try probe.wait(3, 1, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6723), probe.model.layout.tabs[0].nodes[0].ratio, 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3712), probe.model.layout.tabs[0].nodes[2].ratio, 0.00001);
    try probe.host.operate(probe.epoch, 3, 0, .close_pane);
    try probe.wait(2, 1, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6723), probe.model.layout.tabs[0].nodes[0].ratio, 0.00001);
    try probe.host.operate(probe.epoch, 1, 0, .new_tab);
    try probe.wait(3, 2, null);
    try probe.host.operate(probe.epoch, 3, 1, .close_tab);
    try probe.wait(2, 1, null);
    // A second control client changes the layout while the worker is idle.
    var attached = try client.call("session.attach", .{ .session_id = session });
    attached.deinit();
    var external = try client.call("session.new_window", .{ .session_id = session, .layout = .{ .block = .{ .flavor = "com.superlogical.terminal.shell" } } });
    external.deinit();
    try probe.wait(3, 2, null);
    try std.testing.expect(!contains(&probe.engine, "WRONG_SESSION"));
    try probe.host.detach();
    // Rapid reattachment is distinguished by request IDs even when the pane IDs match.
    _ = try probe.host.attach(session);
    probe.request = try probe.host.attach(session);
    probe.panes = 0;
    try probe.wait(3, 2, null);
}

test "Rex input chunks preserve UTF-8 and fail atomically on allocation errors" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, inputChunks, .{});
}

test "rex host rejects invalid local endpoints before starting a worker" {
    try std.testing.expectError(error.InvalidRexSocket, Host.start(std.testing.allocator, "relative.sock"));
    try std.testing.expectError(error.InvalidRexSocket, Host.start(std.testing.allocator, "/tmp/socket\x00extra"));
}

fn inputChunks(a: std.mem.Allocator) !void {
    const host = try a.create(Host);
    const socket = a.dupe(u8, "/unused") catch |err| {
        a.destroy(host);
        return err;
    };
    host.* = .{ .allocator = a, .socket = socket };
    defer host.deinit();
    const bytes = "a" ** 4095 ++ "\xc3\xa9" ++ "z";
    try host.input(7, 1, bytes);
    try std.testing.expectEqual(@as(usize, 2), host.commands.items.len);
    const first = host.commands.items[0].input;
    const second = host.commands.items[1].input;
    try std.testing.expect(std.unicode.utf8ValidateSlice(first.bytes));
    try std.testing.expectEqualStrings("\xc3\xa9z", second.bytes);
    try std.testing.expectError(error.InvalidRexInput, host.input(7, 1, &.{0xff}));
}

test "Rex split resize rejects invalid ratios and pane identities before enqueue" {
    const a = std.testing.allocator;
    const host = try a.create(Host);
    host.* = .{ .allocator = a, .socket = try a.dupe(u8, "/unused") };
    defer host.deinit();
    for ([_]f32{ 0, 1, -0.1, std.math.nan(f32), std.math.inf(f32) }) |ratio| {
        try std.testing.expectError(error.InvalidRexSplitResize, host.resizeSplit(1, .{ .before = 1, .after = 2, .direction = .horizontal, .ratio = ratio }));
    }
    for ([_]u32{ 0, 2 }) |before| {
        try std.testing.expectError(error.InvalidRexSplitResize, host.resizeSplit(1, .{ .before = before, .after = 2, .direction = .vertical, .ratio = 0.5 }));
    }
    try std.testing.expectEqual(@as(usize, 0), host.commands.items.len);
}
