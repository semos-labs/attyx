const std = @import("std");
const rpc = @import("client.zig");
const model = @import("layout.zig");

pub const Session = struct {
    id: model.Block = .{},
    label: [64]u8 = undefined,
    label_len: u8 = 0,
};

pub const Output = struct { epoch: u64, pane: u32, nonce: u64, bytes: []u8 };
pub const View = struct { request: u64, epoch: u64, model: model.View };
pub const JobResult = @import("jobs.zig").Result;
pub const Completion = struct { request: u64, created: ?model.Block = null, session: ?model.Block = null };
pub const Event = union(enum) { request_failed: struct { request: u64, err: anyerror }, job_finished: JobResult, view: View, output: Output, failure: anyerror, completed: Completion, connected, reconnecting: anyerror, sessions_changed };
pub const SessionRequest = @import("session_ops.zig").Request;
pub const Operation = @import("operations.zig").Operation;
pub const authentication = @import("auth.zig");
pub const Block = model.Block;
pub const Identity = @import("identity.zig").Identity;
pub const SplitResize = struct {
    before: u32,
    after: u32,
    direction: enum { horizontal, vertical },
    ratio: f32,
};
const Command = union(enum) {
    attach: struct { session: model.Block, request: u64 },
    operation: struct { epoch: u64, pane: u32, tab: u8, op: Operation, request: u64, text: []u8 },
    session_action: struct { request: u64, args: SessionRequest },
    input: struct { epoch: u64, pane: u32, bytes: []u8 },
    resize: struct { epoch: u64, pane: u32, rows: u16, cols: u16 },
    split_resize: struct { epoch: u64, change: SplitResize, request: u64 },
    detach,
};

/// One network worker per host. The UI owns the terminal engines and consumes
/// queued bytes; the worker never reads or writes renderer state.
pub const Host = struct {
    auth: authentication.Auth = .{},
    allocator: std.mem.Allocator,
    socket: []u8,
    tunnel: ?@import("tunnel.zig").Tunnel = null,
    thread: ?std.Thread = null,
    mutex: std.Thread.Mutex = .{},
    stopping: bool = false,
    request: u64 = 0,
    desired_session: ?model.Block = null,
    generation: u64 = 0,
    online: bool = true,
    ever_connected: bool = false,
    retries: u32 = 0,
    command_id: u64 = 0,
    sessions: [32]Session = undefined,
    session_count: u8 = 0,
    commands: std.ArrayListUnmanaged(Command) = .{},
    events: std.ArrayListUnmanaged(Event) = .{},
    queued_bytes: usize = 0,

    pub fn start(a: std.mem.Allocator, socket: []const u8) !*Host {
        if (std.mem.indexOfScalar(u8, socket, 0) != null) return error.InvalidRexSocket;
        if (!std.mem.startsWith(u8, socket, "ssh://") and (!std.fs.path.isAbsolute(socket) or socket.len > 103)) return error.InvalidRexSocket;
        const self = try a.create(Host);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .socket = try a.dupe(u8, socket), .online = false };
        errdefer a.free(self.socket);
        // Prompt IDs must not alias when an automation client switches servers.
        self.auth.sequence = @as(u64, std.crypto.random.int(u52)) | 1;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn deinit(self: *Host) void {
        self.auth.stop();
        self.mutex.lock();
        self.stopping = true;
        self.mutex.unlock();
        if (self.thread) |thread| thread.join();
        if (self.tunnel) |*tunnel| tunnel.deinit();
        for (self.commands.items) |command| self.freeCommand(command);
        for (self.events.items) |event| self.freeEvent(event);
        self.commands.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.allocator.free(self.socket);
        self.allocator.destroy(self);
    }

    pub fn freeEvent(self: *Host, event: Event) void {
        if (event == .output) self.allocator.free(event.output.bytes);
        if (event == .job_finished) self.allocator.free(event.job_finished.text);
    }

    fn freeCommand(self: *Host, command: Command) void {
        if (command == .input) self.allocator.free(command.input.bytes);
        if (command == .operation) self.allocator.free(command.operation.text);
    }

    pub fn nextEvent(self: *Host) ?Event {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.events.items.len == 0) return null;
        const event = self.events.orderedRemove(0);
        if (event == .output) self.queued_bytes -= event.output.bytes.len;
        return event;
    }

    pub fn copySessions(self: *Host, dest: *[32]Session) u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        @memcpy(dest[0..self.session_count], self.sessions[0..self.session_count]);
        return self.session_count;
    }

    pub fn isStopped(self: *Host) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.stopping;
    }

    pub fn attach(self: *Host, id: []const u8) !u64 {
        const target = try model.Block.init(id);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        var found = false;
        for (self.sessions[0..self.session_count]) |session| if (std.mem.eql(u8, session.id.name(), id)) {
            found = true;
            break;
        };
        if (!found) return error.InvalidRexSession;
        if (self.commands.items.len >= 1024) return error.RexInputOverflow;
        self.request = try std.math.add(u64, self.request, 1);
        try self.commands.append(self.allocator, .{ .attach = .{ .session = target, .request = self.request } });
        self.desired_session = target;
        return self.request;
    }
    pub fn detach(self: *Host) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.desired_session = null;
        if (self.online and !self.stopping) try self.commands.append(self.allocator, .detach);
    }
    pub fn operate(self: *Host, epoch: u64, pane: u32, tab: u8, op: Operation) !void {
        _ = try self.operateTracked(epoch, pane, tab, op, "");
    }
    pub fn operateTracked(self: *Host, epoch: u64, pane: u32, tab: u8, op: Operation, text: []const u8) !u64 {
        if (text.len > @as(usize, if (@import("operations.zig").isWait(op) or op == .popup) 8192 else if (op == .upload) 4096 else 128) or !std.unicode.utf8ValidateSlice(text)) return error.InvalidRexLabel;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        if (!self.online) return error.RexReconnecting;
        if (self.commands.items.len >= 1024) return error.RexInputOverflow;
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        self.command_id = try std.math.add(u64, self.command_id, 1);
        try self.commands.append(self.allocator, .{ .operation = .{ .epoch = epoch, .pane = pane, .tab = tab, .op = op, .request = self.command_id, .text = copy } });
        return self.command_id;
    }
    pub fn sessionAction(self: *Host, args: SessionRequest) !u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        if (!self.online) return error.RexReconnecting;
        if (self.commands.items.len >= 1024) return error.RexInputOverflow;
        self.command_id = try std.math.add(u64, self.command_id, 1);
        try self.commands.append(self.allocator, .{ .session_action = .{ .request = self.command_id, .args = args } });
        return self.command_id;
    }
    pub fn resize(self: *Host, epoch: u64, pane: u32, rows: u16, cols: u16) !void {
        try self.queue(.{ .resize = .{ .epoch = epoch, .pane = pane, .rows = rows, .cols = cols } });
    }
    pub fn resizeSplit(self: *Host, epoch: u64, change: SplitResize) !void {
        _ = try self.resizeSplitTracked(epoch, change);
    }
    pub fn resizeSplitTracked(self: *Host, epoch: u64, change: SplitResize) !u64 {
        if (change.before == 0 or change.after == 0 or change.before == change.after or
            !std.math.isFinite(change.ratio) or change.ratio <= 0 or change.ratio >= 1)
            return error.InvalidRexSplitResize;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        if (!self.online) return error.RexReconnecting;
        if (self.commands.items.len >= 1024) return error.RexInputOverflow;
        self.command_id = try std.math.add(u64, self.command_id, 1);
        try self.commands.append(self.allocator, .{ .split_resize = .{ .epoch = epoch, .change = change, .request = self.command_id } });
        return self.command_id;
    }
    pub fn input(self: *Host, epoch: u64, pane: u32, bytes: []const u8) !void {
        if (bytes.len > 1024 * 1024) return error.RexMessageTooLarge;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRexInput;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        if (!self.online) return error.RexReconnecting;
        const capacity = bytes.len / 4093 + 1;
        if (self.commands.items.len + capacity > 1024) return error.RexInputOverflow;
        try self.commands.ensureUnusedCapacity(self.allocator, capacity);
        const initial = self.commands.items.len;
        errdefer {
            for (self.commands.items[initial..]) |command| self.freeCommand(command);
            self.commands.shrinkRetainingCapacity(initial);
        }
        var offset: usize = 0;
        while (offset < bytes.len) {
            var end = @min(bytes.len, offset + 4096);
            while (end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
            const copy = try self.allocator.dupe(u8, bytes[offset..end]);
            self.commands.appendAssumeCapacity(.{ .input = .{ .epoch = epoch, .pane = pane, .bytes = copy } });
            offset = end;
        }
    }

    fn queue(self: *Host, command: Command) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return error.RexDisconnected;
        if (!self.online) return error.RexReconnecting;
        if (self.commands.items.len >= 1024) return error.RexInputOverflow;
        try self.commands.append(self.allocator, command);
    }

    fn emit(self: *Host, event: Event) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = if (event == .output) event.output.bytes.len else 0;
        if (self.queued_bytes + n > 8 * 1024 * 1024 or self.events.items.len > 4096) return error.RexOutputOverflow;
        try self.events.append(self.allocator, event);
        self.queued_bytes += n;
    }

    fn run(self: *Host) void {
        while (!self.isStopped()) {
            self.work() catch |err| {
                self.mutex.lock();
                self.online = false;
                for (self.commands.items) |command| self.freeCommand(command);
                self.commands.clearRetainingCapacity();
                const retry = !self.stopping and self.ever_connected and @import("recovery.zig").retryable(err);
                if (!retry) self.stopping = true;
                self.retries +|= 1;
                self.mutex.unlock();
                if (!retry) {
                    self.emit(.{ .failure = err }) catch {};
                    return;
                }
                self.emit(.{ .reconnecting = err }) catch return;
                const until = std.time.milliTimestamp() + @as(i64, @intCast(@import("recovery.zig").delay(self.retries)));
                while (!self.isStopped() and std.time.milliTimestamp() < until) std.Thread.sleep(50 * std.time.ns_per_ms);
                continue;
            };
            return;
        }
    }

    fn socketPath(self: *Host) []const u8 {
        return if (self.tunnel) |t| t.socket else self.socket;
    }

    fn setSessions(self: *Host, value: std.json.Value) !void {
        const list = try rpc.field(value, "sessions");
        if (list != .null and list != .array) return error.InvalidRexMessage;
        var sessions: [32]Session = undefined;
        var count: u8 = 0;
        if (list == .array and list.array.items.len > sessions.len) return error.TooManyRexSessions;
        if (list == .array) for (list.array.items) |item| {
            const id = try model.Block.init(try rpc.string(item, "session_id"));
            const label = rpc.string(item, "label") catch id.name();
            var label_len = @min(label.len, 64);
            while (label_len > 0 and !std.unicode.utf8ValidateSlice(label[0..label_len])) label_len -= 1;
            sessions[count] = .{ .id = id, .label_len = @intCast(label_len) };
            @memcpy(sessions[count].label[0..sessions[count].label_len], label[0..sessions[count].label_len]);
            count += 1;
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        self.session_count = count;
        @memcpy(self.sessions[0..count], sessions[0..count]);
    }

    fn installView(self: *Host, client: *rpc.Client, data: *[32]?rpc.Data, view: *model.View, value: std.json.Value, session: model.Block, request: u64, epoch: *u64) !void {
        const next = try model.decode(value);
        closeData(data);
        epoch.* = try std.math.add(u64, epoch.*, 1);
        view.* = next;
        try self.emit(.{ .view = .{ .request = request, .epoch = epoch.*, .model = next } });
        for (view.blocks[0..view.count], 0..) |*block, i| {
            data[i] = try rpc.Data.connect(client, self.socketPath(), session.name(), block.name());
        }
    }

    fn work(self: *Host) !void {
        if (std.mem.startsWith(u8, self.socket, "ssh://")) {
            self.tunnel = try @import("tunnel.zig").Tunnel.open(self.allocator, self.socket, &self.auth);
        }
        defer {
            if (self.tunnel) |*t| t.deinit();
            self.tunnel = null;
        }
        var client = try rpc.Client.connect(self.allocator, self.socketPath());
        defer client.deinit();
        var listed = try client.call("session.attach_all", .{ .event_scope = "session" });
        defer listed.deinit();
        try self.setSessions(try rpc.field(listed.value, "payload"));
        var list_seq = try rpc.integer(listed.value, "seq");
        self.mutex.lock();
        self.online = true;
        self.ever_connected = true;
        self.retries = 0;
        const restore: ?Command = if (self.desired_session) |saved| .{ .attach = .{ .session = saved, .request = self.request } } else null;
        self.mutex.unlock();
        var restoring = restore;
        try self.emit(.connected);
        var data: [32]?rpc.Data = .{null} ** 32;
        defer closeData(&data);
        var view = model.View{};
        var session: ?model.Block = null;
        var request: u64 = 0;
        var epoch: u64 = self.generation;
        defer self.generation = epoch;
        var jobs = @import("jobs.zig").Jobs{};
        var view_seq: i64 = 0;
        var refresh_view = false;
        var refresh_sessions = false;
        while (true) {
            var completed: ?Completion = null;
            self.mutex.lock();
            const stopping = self.stopping;
            const command: ?Command = if (restoring) |target| target else if (self.commands.items.len > 0) self.commands.orderedRemove(0) else null;
            restoring = null;
            self.mutex.unlock();
            if (stopping) {
                if (command) |cmd| self.freeCommand(cmd);
                return;
            }
            if (command) |cmd| {
                defer self.freeCommand(cmd);
                switch (cmd) {
                    .attach => |target| {
                        self.mutex.lock();
                        const latest = self.request;
                        const wanted = self.desired_session != null;
                        self.mutex.unlock();
                        if (!wanted or target.request != latest or (session != null and request == target.request)) continue;
                        jobs.count = 0;
                        closeData(&data);
                        if (session) |old| {
                            var detached = try client.call("session.detach", .{ .session_id = old.name() });
                            detached.deinit();
                        }
                        session = target.session;
                        request = target.request;
                        var attached = try client.call("session.attach", .{ .session_id = target.session.name() });
                        defer attached.deinit();
                        var ownership = try client.call("session.own_block", .{ .session_id = target.session.name(), .mode = "take" });
                        ownership.deinit();
                        var current = try client.call("session.view", .{ .session_id = target.session.name() });
                        defer current.deinit();
                        view_seq = try rpc.integer(current.value, "seq");
                        try self.installView(&client, &data, &view, try rpc.field(current.value, "payload"), target.session, request, &epoch);
                        refresh_view = false;
                    },
                    .detach => {
                        jobs.count = 0;
                        closeData(&data);
                        if (session) |old| {
                            var reply = try client.call("session.detach", .{ .session_id = old.name() });
                            reply.deinit();
                        }
                        session = null;
                        view = .{};
                        refresh_view = false;
                    },
                    .input => |input_data| {
                        if (input_data.epoch != epoch or session == null or input_data.pane == 0 or input_data.pane > view.count) continue;
                        var reply = client.blockCall(session.?.name(), view.blocks[input_data.pane - 1].name(), "com.superlogical.terminal.write", .{ .data = input_data.bytes }) catch |err| {
                            if (@import("recovery.zig").retryable(err)) return err;
                            try self.emit(.{ .failure = err });
                            continue;
                        };
                        reply.deinit();
                    },
                    .resize => |size| {
                        if (size.epoch != epoch or session == null or size.pane == 0 or size.pane > view.count) continue;
                        var reply = client.blockCall(session.?.name(), view.blocks[size.pane - 1].name(), "com.superlogical.terminal.resize", .{ .columns = size.cols, .rows = size.rows }) catch |err| {
                            if (@import("recovery.zig").retryable(err)) return err;
                            try self.emit(.{ .failure = err });
                            continue;
                        };
                        reply.deinit();
                    },
                    .split_resize => |size| {
                        const change = size.change;
                        if (size.epoch != epoch or session == null or change.before > view.count or change.after > view.count) continue;
                        var reply = client.call("session.resize_pane", .{
                            .session_id = session.?.name(),
                            .before_block_id = view.blocks[change.before - 1].name(),
                            .after_block_id = view.blocks[change.after - 1].name(),
                            .direction = @tagName(change.direction),
                            .ratio = change.ratio,
                        }) catch |err| {
                            if (@import("recovery.zig").retryable(err)) return err;
                            try self.emit(.{ .request_failed = .{ .request = size.request, .err = err } });
                            refresh_view = true;
                            continue;
                        };
                        reply.deinit();
                        completed = .{ .request = size.request };
                        refresh_view = true;
                    },
                    .session_action => |op| {
                        const created = @import("session_ops.zig").perform(&client, &view, op.args) catch |err| {
                            if (@import("recovery.zig").retryable(err)) return err;
                            try self.emit(.{ .request_failed = .{ .request = op.request, .err = err } });
                            continue;
                        };
                        completed = .{ .request = op.request, .session = created };
                        refresh_sessions = true;
                        refresh_view = session != null;
                        if (op.args.op == .delete and session != null and std.mem.eql(u8, session.?.name(), op.args.session.?.name())) refresh_view = false;
                    },
                    .operation => |op| {
                        if (op.epoch != epoch or session == null) continue;
                        const created = (if (op.op == .upload) blk: {
                            if (op.pane == 0 or op.pane > view.count) return error.InvalidRexPane;
                            @import("upload.zig").send(&client, self.socketPath(), session.?.name(), view.blocks[op.pane - 1].name(), op.text) catch |err| break :blk @as(anyerror!?model.Block, err);
                            break :blk @as(anyerror!?model.Block, null);
                        } else @import("operations.zig").perform(&client, session.?.name(), &view, op.pane, op.tab, op.op, op.text)) catch |err| {
                            if (@import("recovery.zig").retryable(err)) return err;
                            try self.emit(.{ .request_failed = .{ .request = op.request, .err = err } });
                            continue;
                        };
                        if (@import("operations.zig").isWait(op.op)) try jobs.add(op.request, created orelse return error.InvalidRexMessage);
                        completed = .{ .request = op.request, .created = created };
                        if (op.op != .focus_pane and op.op != .upload) refresh_view = true;
                    },
                }
            }
            if (session) |selected| {
                if (try jobs.poll(&client, selected.name())) |result| {
                    self.emit(.{ .job_finished = result }) catch |err| {
                        self.allocator.free(result.text);
                        return err;
                    };
                    refresh_view = true;
                }
            }
            var fds: [33]std.posix.pollfd = undefined;
            fds[0] = .{ .fd = client.connection.stream.handle, .events = std.posix.POLL.IN, .revents = 0 };
            for (0..view.count) |i| fds[i + 1] = .{ .fd = if (data[i]) |d| d.connection.stream.handle else -1, .events = std.posix.POLL.IN, .revents = 0 };
            _ = try std.posix.poll(fds[0 .. view.count + 1], 20);
            if (fds[0].revents != 0) {
                if (try client.receiveEvent()) |event| {
                    var owned = event;
                    errdefer owned.deinit();
                    if (client.events.items.len >= 1024) return error.RexEventOverflow;
                    try client.events.append(self.allocator, owned);
                }
            }
            var refresh_list = refresh_sessions;
            refresh_sessions = false;
            while (client.events.items.len > 0) {
                var event = client.events.orderedRemove(0);
                defer event.deinit();
                const seq = try rpc.integer(event.value, "seq");
                const envelope = try rpc.field(event.value, "payload");
                const kind = try rpc.string(envelope, "type");
                if (seq > list_seq and (std.mem.eql(u8, kind, "session_created") or std.mem.eql(u8, kind, "session_destroyed") or std.mem.eql(u8, kind, "session_moved"))) refresh_list = true;
                if (std.mem.eql(u8, kind, "event_dropped")) {
                    refresh_list = true;
                    refresh_view = session != null;
                }
                if (std.mem.eql(u8, kind, "session_event")) {
                    const payload = try rpc.field(envelope, "payload");
                    const inner = try rpc.field(payload, "event");
                    const name = try rpc.string(inner, "type");
                    if (seq > list_seq and std.mem.eql(u8, name, "session_label_changed")) refresh_list = true;
                    if (session) |selected| {
                        if (seq > view_seq and std.mem.eql(u8, try rpc.string(payload, "session_id"), selected.name()) and std.mem.eql(u8, name, "session_view_changed")) {
                            const revision = try rpc.integer(try rpc.field(inner, "payload"), "revision");
                            if (revision > view.revision) refresh_view = true;
                        }
                    }
                }
            }
            client.events.clearRetainingCapacity();
            if (refresh_list) {
                var reply = try client.call("session.list", struct {}{});
                defer reply.deinit();
                list_seq = try rpc.integer(reply.value, "seq");
                try self.setSessions(try rpc.field(reply.value, "payload"));
                try self.emit(.sessions_changed);
                if (session) |selected| {
                    var found = false;
                    for (self.sessions[0..self.session_count]) |item| if (std.mem.eql(u8, item.id.name(), selected.name())) {
                        found = true;
                        break;
                    };
                    if (!found) {
                        closeData(&data);
                        view = .{};
                        epoch += 1;
                        try self.emit(.{ .view = .{ .request = request, .epoch = epoch, .model = view } });
                        session = null;
                        refresh_view = false;
                    }
                }
            }
            if (refresh_view and session != null) {
                var reply = try client.call("session.view", .{ .session_id = session.?.name() });
                defer reply.deinit();
                view_seq = try rpc.integer(reply.value, "seq");
                try self.installView(&client, &data, &view, try rpc.field(reply.value, "payload"), session.?, request, &epoch);
                refresh_view = false;
                if (completed) |id| try self.emit(.{ .completed = id });
                continue;
            }
            if (completed) |id| try self.emit(.{ .completed = id });
            for (0..view.count) |i| {
                if (fds[i + 1].revents == 0 or data[i] == null) continue;
                const d = &data[i].?;
                const bytes = d.receive() catch {
                    d.reconnect(self.socketPath()) catch {
                        refresh_view = true;
                    };
                    continue;
                };
                errdefer self.allocator.free(bytes);
                try self.emit(.{ .output = .{ .epoch = epoch, .pane = @intCast(i + 1), .nonce = d.nonce, .bytes = bytes } });
                d.offset += bytes.len;
            }
        }
    }
};

fn closeData(data: *[32]?rpc.Data) void {
    for (data) |*item| {
        if (item.*) |*d| {
            d.connection.send(8, &.{ 3, 232 }) catch {};
            d.connection.close();
        }
        item.* = null;
    }
}

test "Rex session discovery rejects excess entries and truncates labels at UTF-8 boundaries" {
    const a = std.testing.allocator;
    var host = Host{ .allocator = a, .socket = &.{} };
    const Entry = struct { session_id: []const u8 = "session:x", label: []const u8 = "a" ** 63 ++ "é" };
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .sessions = [_]Entry{.{}} }, .{});
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    try host.setSessions(parsed.value);
    try std.testing.expectEqualStrings("a" ** 63, host.sessions[0].label[0..host.sessions[0].label_len]);
    const excess = try std.json.Stringify.valueAlloc(a, .{ .sessions = [_]Entry{.{}} ** 33 }, .{});
    defer a.free(excess);
    var oversized = try std.json.parseFromSlice(std.json.Value, a, excess, .{});
    defer oversized.deinit();
    try std.testing.expectError(error.TooManyRexSessions, host.setSessions(oversized.value));
    try std.testing.expectEqual(@as(u8, 1), host.session_count);
}
