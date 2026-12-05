const std = @import("std");
const protocol = @import("protocol.zig");
const queue = @import("queue.zig");
const handler = @import("handler.zig");
const terminal = @import("../app/terminal.zig");
const Ctx = terminal.PtyThreadCtx;
const rex = @import("../app/ui/rex_ui.zig");
const actions = @import("../app/ui/actions.zig");
const Operation = @import("attyx").rex_host.Operation;

const Goal = union(enum) { connected, attached, completed: u64 };

fn wait(ctx: *Ctx, goal: Goal) !void {
    const deadline = std.time.milliTimestamp() + 15000;
    while (std.time.milliTimestamp() < deadline) {
        rex.tick(ctx);
        if (goal == .connected and ctx.rex.?.host.auth.peek() != null) return;
        const state = ctx.rex orelse return error.RexNotConnected;
        if (state.last_error) |err| return err;
        if (state.reconnecting) return error.RexReconnecting;
        const ready = switch (goal) {
            .connected => state.connected,
            .attached => state.active and state.selected == state.displayed and state.staging == null and ctx.session_client.?.rex_epoch == state.epoch,
            .completed => |id| state.completed.request >= id and state.staging == null,
        };
        if (ready) return;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    return error.RexTimeout;
}

fn operate(ctx: *Ctx, pane: u32, tab: u8, op: Operation, text: []const u8) !void {
    const state = ctx.rex orelse return error.RexNotConnected;
    if (!state.active or state.selected != state.displayed or state.staging != null) return error.RexSessionLoading;
    state.last_error = null;
    const id = try state.host.operateTracked(ctx.session_client.?.rex_epoch, pane, tab, op, text);
    try wait(ctx, .{ .completed = id });
}

/// All transports enter here through the ordinary IPC dispatcher. The same
/// Host, snapshot decoder and engines also serve the interactive session picker.
pub fn handle(cmd: *queue.IpcCommand, ctx: *Ctx, kind: protocol.MessageType) void {
    control(cmd, ctx, kind) catch |err| handler.sendError(cmd, @errorName(err));
}

fn control(cmd: *queue.IpcCommand, ctx: *Ctx, kind: protocol.MessageType) !void {
    const payload = cmd.payload[0..cmd.payload_len];
    switch (kind) {
        .rex_servers => {
            const Entry = struct { endpoint: []const u8, name: []const u8, session_id: []const u8, connected: bool, selected: bool, authentication_required: bool };
            var entries: [8]Entry = undefined;
            var count: usize = 0;
            for (ctx.rex_servers) |server| if (server) |state| {
                entries[count] = .{ .endpoint = state.host.socket, .name = state.server_name[0..state.server_name_len], .session_id = state.session_id[0..state.session_id_len], .connected = state.connected and !state.host.isStopped(), .selected = ctx.rex == state, .authentication_required = state.host.auth.peek() != null };
                count += 1;
            };
            const json = try std.json.Stringify.valueAlloc(ctx.allocator, entries[0..count], .{});
            defer ctx.allocator.free(json);
            handler.sendOk(cmd, json);
        },
        .rex_server_rename => {
            const Rename = struct { endpoint: []const u8, name: []const u8 };
            const parsed = try std.json.parseFromSlice(Rename, ctx.allocator, payload, .{});
            defer parsed.deinit();
            try @import("../app/ui/rex_servers.zig").rename(ctx, parsed.value.endpoint, parsed.value.name);
            handler.sendOk(cmd, "{\"renamed\":true}");
        },
        .rex_forget => {
            try @import("../app/ui/rex_servers.zig").forget(ctx, payload);
            handler.sendOk(cmd, "{\"forgotten\":true}");
        },
        .rex_connect => {
            try rex.connectChecked(ctx, payload, false);
            try wait(ctx, .connected);
            handler.sendOk(cmd, if (ctx.rex.?.connected) "{\"connected\":true}" else "{\"connected\":false,\"authentication_required\":true}");
        },
        .rex_attach => {
            try rex.selectChecked(ctx, payload);
            // A previous active session is not proof that this request is ready.
            const previous_epoch = ctx.rex.?.epoch;
            const deadline = std.time.milliTimestamp() + 15000;
            while (ctx.rex.?.epoch == previous_epoch) {
                rex.tick(ctx);
                if (ctx.rex.?.last_error) |err| return err;
                if (std.time.milliTimestamp() >= deadline) return error.RexTimeout;
                std.Thread.sleep(10 * std.time.ns_per_ms);
            }
            try wait(ctx, .attached);
            handler.sendOk(cmd, "{\"attached\":true}");
        },
        .rex_detach => {
            if (ctx.rex) |state| {
                if (state.active) {
                    @import("../app/ui/session_picker_ui.zig").switchToDefaultSession(ctx);
                    if (state.active) return error.LocalSessionAttachFailed;
                } else rex.leave(ctx);
            }
            handler.sendOk(cmd, "{\"attached\":false}");
        },
        .rex_create, .rex_rename, .rex_delete, .rex_move => {
            const state = ctx.rex orelse return error.RexNotConnected;
            const Request = @import("attyx").rex_host.SessionRequest;
            var args: Request = undefined;
            const Rename = struct { id: []const u8, label: []const u8 };
            var rename: ?std.json.Parsed(Rename) = null;
            defer if (rename) |*r| r.deinit();
            switch (kind) {
                .rex_create => args = try Request.init(.create, null, payload),
                .rex_delete => args = try Request.init(.delete, payload, ""),
                .rex_rename => {
                    rename = try std.json.parseFromSlice(Rename, ctx.allocator, payload, .{});
                    args = try Request.init(.rename, rename.?.value.id, rename.?.value.label);
                },
                .rex_move => {
                    if (!state.active) return error.RexNotAttached;
                    args = try Request.init(.move_window, state.session_id[0..state.session_id_len], "");
                    args.destination = try @import("attyx").rex_host.Block.init(payload);
                    args.tab = ctx.tab_mgr.active;
                },
                else => unreachable,
            }
            state.last_error = null;
            const id = try state.host.sessionAction(args);
            try wait(ctx, .{ .completed = id });
            const json = try std.json.Stringify.valueAlloc(ctx.allocator, .{ .session_id = if (state.completed.session) |*session| session.name() else @as(?[]const u8, null) }, .{});
            defer ctx.allocator.free(json);
            handler.sendOk(cmd, json);
        },
        .rex_resize => {
            const state = ctx.rex orelse return error.RexNotConnected;
            if (!state.active) return error.RexNotAttached;
            var parsed = try std.json.parseFromSlice(@import("attyx").rex_host.SplitResize, ctx.allocator, payload, .{});
            defer parsed.deinit();
            var change = parsed.value;
            const before = ctx.tab_mgr.findPaneById(change.before) orelse return error.InvalidRexPane;
            const after = ctx.tab_mgr.findPaneById(change.after) orelse return error.InvalidRexPane;
            change.before = before.daemon_pane_id orelse return error.InvalidRexPane;
            change.after = after.daemon_pane_id orelse return error.InvalidRexPane;
            state.last_error = null;
            const id = try state.host.resizeSplitTracked(ctx.session_client.?.rex_epoch, change);
            try wait(ctx, .{ .completed = id });
            handler.sendOk(cmd, "{\"resized\":true}");
        },
        .rex_auth => {
            const state = ctx.rex orelse return error.RexNotConnected;
            const Response = struct { id: u64, answer: ?[]const u8 };
            var response = try std.json.parseFromSlice(Response, ctx.allocator, payload, .{});
            defer response.deinit();
            defer std.crypto.secureZero(u8, cmd.payload[0..cmd.payload_len]);
            defer if (response.value.answer) |answer| std.crypto.secureZero(u8, @constCast(answer));
            try state.host.auth.respond(response.value.id, response.value.answer);
            handler.sendOk(cmd, "{\"submitted\":true}");
        },
        .rex_list => {
            const state = ctx.rex orelse return error.RexNotConnected;
            var sessions: [32]@import("attyx").rex_host.Session = undefined;
            const count = state.host.copySessions(&sessions);
            const Entry = struct { id: []const u8, label: []const u8, active: bool };
            var entries: [32]Entry = undefined;
            for (sessions[0..count], 0..) |*session, i| entries[i] = .{
                .id = session.id.name(),
                .label = session.label[0..session.label_len],
                .active = state.active and std.mem.eql(u8, session.id.name(), state.session_id[0..state.session_id_len]),
            };
            const json = try std.json.Stringify.valueAlloc(ctx.allocator, entries[0..count], .{});
            defer ctx.allocator.free(json);
            handler.sendOk(cmd, json);
        },
        .rex_status => {
            const state = ctx.rex;
            const prompt = if (state) |s| s.host.auth.peek() else null;
            const authentication = if (prompt) |*p| .{ .id = p.id, .prompt = p.message(), .confirm = p.confirm } else null;
            const json = try std.json.Stringify.valueAlloc(ctx.allocator, .{
                .authentication = authentication,
                .reconnecting = if (state) |s| s.reconnecting else false,
                .connected = if (state) |s| s.connected and !s.host.isStopped() else false,
                .active = if (state) |s| s.active else false,
                .loading = if (state) |s| s.selected != s.displayed or s.staging != null else false,
                .session_id = if (state) |s| s.session_id[0..s.session_id_len] else "",
                .err = if (state) |s| if (s.last_error) |err| @errorName(err) else @as(?[]const u8, null) else null,
            }, .{});
            defer ctx.allocator.free(json);
            handler.sendOk(cmd, json);
        },
        else => return error.UnsupportedRexOperation,
    }
}

pub fn handleActive(cmd: *queue.IpcCommand, ctx: *Ctx, kind: protocol.MessageType) bool {
    const state = ctx.rex orelse return false;
    if (!state.active) return false;
    return active(cmd, ctx, kind) catch |err| {
        handler.sendError(cmd, @errorName(err));
        return true;
    };
}

fn active(cmd: *queue.IpcCommand, ctx: *Ctx, kind: protocol.MessageType) !bool {
    const payload = cmd.payload[0..cmd.payload_len];
    var pane = ctx.tab_mgr.activePane();
    var tab = ctx.tab_mgr.active;
    const targeted = switch (kind) {
        .pane_close_targeted, .pane_zoom_targeted, .pane_focus_targeted, .pane_rotate_targeted, .send_keys_pane, .send_text_pane => true,
        else => false,
    };
    if (targeted) {
        if (payload.len < 4) return error.InvalidRexPane;
        const id = std.mem.readInt(u32, payload[0..4], .little);
        const found = ctx.tab_mgr.findPaneWithLayout(id) orelse return error.InvalidRexPane;
        pane = found.pane;
        for (ctx.tab_mgr.tabs[0..ctx.tab_mgr.count], 0..) |*layout, i| {
            if (layout.* != null and &layout.*.? == found.layout) {
                tab = @intCast(i);
                break;
            }
        }
    }
    switch (kind) {
        .tab_close_targeted, .tab_rename_targeted => {
            if (payload.len < 1 or payload[0] >= ctx.tab_mgr.count) return error.InvalidRexTab;
            tab = payload[0];
            pane = ctx.tab_mgr.tabs[tab].?.focusedPane();
        },
        else => {},
    }
    const remote = pane.daemon_pane_id orelse return error.InvalidRexPane;
    switch (kind) {
        .send_keys, .send_text, .send_keys_pane, .send_text_pane => {
            if (ctx.rex.?.selected != ctx.rex.?.displayed or ctx.rex.?.staging != null) return error.RexSessionLoading;
            try ctx.session_client.?.sendPaneInput(remote, if (targeted) payload[4..] else payload);
        },
        .tab_create, .split_vertical, .split_horizontal => {
            try operate(ctx, remote, tab, switch (kind) {
                .tab_create => .new_tab,
                .split_vertical => .split_vertical,
                else => .split_horizontal,
            }, "");
            const block = ctx.rex.?.created.created orelse return error.RexCreatedPaneMissing;
            const identities = &ctx.rex.?.identities;
            const id = for (identities.blocks[0..identities.count], 0..) |known, i| {
                if (std.mem.eql(u8, block.name(), known.name())) break identities.ids[i];
            } else return error.RexCreatedPaneMissing;
            const created = ctx.tab_mgr.findPaneById(id) orelse return error.RexCreatedPaneMissing;
            if (payload.len > 0) {
                const command = try std.mem.concat(ctx.allocator, u8, &.{ payload, "\n" });
                defer ctx.allocator.free(command);
                try ctx.session_client.?.sendPaneInput(created.daemon_pane_id.?, command);
            }
            var buf: [16]u8 = undefined;
            handler.sendOk(cmd, try std.fmt.bufPrint(&buf, "{d}", .{created.ipc_id}));
            return true;
        },
        .tab_close, .tab_close_targeted => try operate(ctx, remote, tab, .close_tab, ""),
        .pane_close, .pane_close_targeted => try operate(ctx, remote, tab, .close_pane, ""),
        .pane_zoom_toggle, .pane_zoom_targeted => try operate(ctx, remote, tab, .zoom, ""),
        .pane_rotate, .pane_rotate_targeted => try operate(ctx, remote, tab, .rotate, ""),
        .tab_move_left => try operate(ctx, remote, tab, .move_left, ""),
        .tab_move_right => try operate(ctx, remote, tab, .move_right, ""),
        .tab_rename, .tab_rename_targeted => try operate(ctx, remote, tab, .rename_tab, if (kind == .tab_rename_targeted) payload[1..] else payload),
        .pane_focus_targeted, .tab_next, .tab_prev, .tab_select => {
            if (kind == .tab_next) tab = (tab + 1) % ctx.tab_mgr.count;
            if (kind == .tab_prev) tab = if (tab == 0) ctx.tab_mgr.count - 1 else tab - 1;
            if (kind == .tab_select) {
                if (payload.len != 1 or payload[0] == 0 or payload[0] > ctx.tab_mgr.count) return error.InvalidRexTab;
                tab = payload[0] - 1;
            }
            if (kind != .pane_focus_targeted) pane = ctx.tab_mgr.tabs[tab].?.focusedPane();
            const found = ctx.tab_mgr.findPaneWithLayout(pane.ipc_id).?;
            found.layout.focused = found.pool_idx;
            ctx.tab_mgr.active = tab;
            try operate(ctx, pane.daemon_pane_id.?, tab, .focus_pane, "");
            actions.switchActiveTab(ctx);
        },
        .send_image => {
            if (payload.len < 5) return error.InvalidRexImage;
            const id = std.mem.readInt(u32, payload[0..4], .little);
            const target = if (id == 0) pane else ctx.tab_mgr.findPaneById(id) orelse return error.InvalidRexPane;
            try operate(ctx, target.daemon_pane_id orelse return error.InvalidRexPane, tab, .upload, payload[4..]);
        },
        .tab_create_wait, .split_vertical_wait, .split_horizontal_wait => {
            if (payload.len == 0) return error.MissingRexCommand;
            const state = ctx.rex.?;
            const slot = try state.waiters.slot();
            const request = try state.host.operateTracked(ctx.session_client.?.rex_epoch, remote, tab, switch (kind) {
                .tab_create_wait => .new_tab_wait,
                .split_vertical_wait => .split_vertical_wait,
                else => .split_horizontal_wait,
            }, payload);
            state.waiters.entries[slot] = .{ .request = request, .fd = cmd.response_fd };
            cmd.response_fd = -1;
            return true;
        },
        .popup => try operate(ctx, remote, tab, .popup, payload),
        else => return false,
    }
    handler.sendOk(cmd, "");
    return true;
}
