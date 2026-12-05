const std = @import("std");
const attyx = @import("attyx");
const terminal = @import("../terminal.zig");
const Ctx = terminal.PtyThreadCtx;
const TabManager = @import("../tab_manager.zig").TabManager;
const codec = @import("../layout_codec.zig");
const actions = @import("actions.zig");
const publish = @import("publish.zig");

pub const State = struct {
    waiters: @import("rex_jobs.zig").Waiters = .{},
    server_index: u8 = 0,
    server_name: [64]u8 = undefined,
    server_name_len: u8 = 0,
    remembered: bool = false,
    restore_session: bool = false,
    auth_input: attyx.overlay_rex_auth.Input = .{},
    host: *attyx.rex_host.Host,
    streams: [32]?attyx.rex_stream.Stream = .{null} ** 32,
    staging: ?TabManager = null,
    pane_count: u8 = 0,
    selected: ?u64 = null,
    displayed: ?u64 = null,
    requested_id: [64]u8 = undefined,
    requested_id_len: u8 = 0,
    epoch: u64 = 0,
    session_id: [64]u8 = undefined,
    session_id_len: u8 = 0,
    active: bool = false,
    last_focus: u32 = 0,
    connected: bool = false,
    reconnecting: bool = false,
    last_error: ?anyerror = null,
    show_picker: bool = true,
    identities: attyx.rex_host.Identity = .{},
    completed: attyx.rex_host.Completion = .{ .request = 0 },
    pending_create: ?u64 = null,
    create_after_connect: bool = false,
    created: attyx.rex_host.Completion = .{ .request = 0 },
};

pub fn message(ctx: *Ctx, text: []const u8) void {
    if (ctx.overlay_mgr) |mgr| attyx.overlay_toast.showToast(mgr, text[0..@min(text.len, 60)], ctx.grid_cols, ctx.grid_rows);
    publish.publishOverlays(ctx);
}

pub fn connect(ctx: *Ctx, endpoint: []const u8) void {
    connectChecked(ctx, endpoint, true) catch |err| {
        message(ctx, @errorName(err));
    };
}

pub fn connectChecked(ctx: *Ctx, endpoint: []const u8, show_picker: bool) !void {
    if (ctx.session_client == null) return error.SessionsNotEnabled;
    const path = if (std.mem.startsWith(u8, endpoint, "unix://")) endpoint[7..] else endpoint;
    _ = try @import("rex_servers.zig").add(ctx, path, show_picker);
    message(ctx, "Connecting to Rex...");
}

pub fn deinit(ctx: *Ctx) void {
    for (&ctx.rex_servers) |*slot| if (slot.*) |state| {
        destroy(ctx, state);
        slot.* = null;
    };
    ctx.rex = null;
}

pub fn destroy(ctx: *Ctx, state: *State) void {
    if (ctx.session_client) |sc| if (sc.rex_host == state.host) {
        sc.rex_host = null;
    };
    state.waiters.cancel("RexDisconnected");
    state.auth_input.clear();
    state.identities.deinit(ctx.allocator);
    state.host.deinit();
    if (state.staging) |*mgr| mgr.deinit();
    for (&state.streams) |*stream| if (stream.*) |*s| s.deinit();
    ctx.allocator.destroy(state);
}

pub const appendEntries = @import("rex_servers.zig").appendEntries;

pub fn select(ctx: *Ctx, id: []const u8) void {
    selectChecked(ctx, id) catch |err| {
        message(ctx, @errorName(err));
    };
}

pub fn selectChecked(ctx: *Ctx, id: []const u8) !void {
    const state = ctx.rex orelse return error.RexNotConnected;
    const request = try state.host.attach(id);
    state.waiters.cancel("RexSessionChanged: command may still be running");
    state.last_error = null;
    state.selected = request;
    @memcpy(state.requested_id[0..id.len], id);
    state.requested_id_len = @intCast(id.len);
    message(ctx, "Loading Rex session...");
}

pub fn leave(ctx: *Ctx) void {
    const state = ctx.rex orelse return;
    if (ctx.session_client) |sc| sc.rex_host = null;
    state.waiters.cancel("RexDetached");
    state.host.detach() catch {};
    state.active = false;
    state.selected = null;
    state.displayed = null;
    @import("rex_servers.zig").save(ctx);
    if (state.staging) |*mgr| mgr.deinit();
    state.staging = null;
}

pub fn focus(ctx: *Ctx) void {
    const state = ctx.rex orelse return;
    const sc = ctx.session_client orelse return;
    if (!state.active or state.selected != state.displayed or state.staging != null or ctx.tab_mgr.count == 0) return;
    const pane = ctx.tab_mgr.activePane().daemon_pane_id orelse return;
    if (pane == state.last_focus) return;
    state.host.operate(sc.rex_epoch, pane, ctx.tab_mgr.active, .focus_pane) catch return;
    state.last_focus = pane;
}

pub fn handleAction(ctx: *Ctx, action: @import("../../config/keybinds.zig").Action) bool {
    const state = ctx.rex orelse return false;
    if (!state.active) return false;
    const operation: attyx.rex_host.Operation = switch (action) {
        .pane_resize_left, .pane_resize_right, .pane_resize_up, .pane_resize_down, .pane_resize_grow, .pane_resize_shrink => {
            return state.selected != state.displayed or state.staging != null;
        },
        .pane_rotate => .rotate,
        .tab_new => .new_tab,
        .tab_close => .close_tab,
        .split_vertical => .split_vertical,
        .split_horizontal => .split_horizontal,
        .pane_close => .close_pane,
        .pane_zoom_toggle => .zoom,
        .tab_move_left => .move_left,
        .tab_move_right => .move_right,
        else => return false,
    };
    if (state.selected != state.displayed or state.staging != null) {
        message(ctx, "Rex session is still loading");
        return true;
    }
    const sc = ctx.session_client orelse return true;
    state.host.operate(sc.rex_epoch, ctx.tab_mgr.activePane().daemon_pane_id orelse return true, ctx.tab_mgr.active, operation) catch {
        message(ctx, "Rex operation could not be sent");
    };
    return true;
}

pub fn sessionAction(ctx: *Ctx, action: attyx.overlay_session_picker.PickerAction) void {
    const request = action.rex_action;
    if (request.op != .move) {
        const target = ctx.rex_servers[request.server] orelse return;
        @import("rex_servers.zig").activate(ctx, target) catch return;
    }
    const state = ctx.rex orelse return;
    const Request = attyx.rex_host.SessionRequest;
    var args = Request.init(switch (request.op) {
        .create => .create,
        .rename => .rename,
        .delete => .delete,
        .move => .move_window,
    }, if (request.op == .create) null else if (request.op == .move) state.session_id[0..state.session_id_len] else request.id, request.label) catch |err| {
        state.last_error = err;
        message(ctx, @errorName(err));
        return;
    };
    if (request.op == .move) {
        args.destination = attyx.rex_host.Block.init(request.id) catch return;
        args.tab = ctx.tab_mgr.active;
    }
    state.last_error = null;
    const id = state.host.sessionAction(args) catch |err| {
        state.last_error = err;
        message(ctx, @errorName(err));
        return;
    };
    if (request.op == .create) state.pending_create = id;
}

pub fn resizeSplit(ctx: *Ctx, branch: u8) void {
    const state = ctx.rex orelse return;
    const sc = ctx.session_client orelse return;
    if (!state.active or state.selected != state.displayed or state.staging != null) return;
    const change = splitResize(ctx.tab_mgr.activeLayout(), branch) orelse return;
    state.host.resizeSplit(sc.rex_epoch, change) catch |err| {
        state.last_error = err;
        message(ctx, "Rex split resize could not be sent");
    };
}

pub fn splitResize(layout: *const @import("../split_layout.zig").SplitLayout, branch: u8) ?attyx.rex_host.SplitResize {
    if (branch >= layout.pool.len or layout.pool[branch].tag != .branch) return null;
    const node = layout.pool[branch];
    var panes: [2]u32 = undefined;
    for (node.children, 0..) |child, side| {
        var index = child;
        while (index < layout.pool.len and layout.pool[index].tag == .branch) index = layout.pool[index].children[0];
        if (index >= layout.pool.len or layout.pool[index].tag != .leaf) return null;
        const pane = layout.pool[index].pane orelse return null;
        panes[side] = pane.daemon_pane_id orelse return null;
    }
    return .{ .before = panes[0], .after = panes[1], .direction = if (node.direction == .vertical) .horizontal else .vertical, .ratio = node.ratio };
}

pub fn tick(ctx: *Ctx) void {
    @import("rex_servers.zig").background(ctx);
    @import("rex_auth.zig").tick(ctx);
    const state = ctx.rex orelse return;
    while (state.host.nextEvent()) |event| {
        defer state.host.freeEvent(event);
        switch (event) {
            .job_finished => |result| state.waiters.finish(result),
            .request_failed => |failure| {
                state.last_error = failure.err;
                state.waiters.reject(failure.request, failure.err);
                message(ctx, @errorName(failure.err));
            },
            .completed => |result| {
                state.completed = result;
                if (result.created != null) state.created = result;
                if (state.pending_create == result.request and result.session != null) {
                    state.pending_create = null;
                    select(ctx, result.session.?.name());
                }
            },
            .connected => {
                state.connected = true;
                state.remembered = true;
                @import("rex_servers.zig").save(ctx);
                if (state.restore_session) {
                    state.restore_session = false;
                    select(ctx, state.session_id[0..state.session_id_len]);
                }
                state.reconnecting = false;
                state.last_error = null;
                if (state.create_after_connect) {
                    @import("rex_create.zig").ready(ctx, state);
                    continue;
                }
                message(ctx, if (state.active) "Rex reconnected" else "Rex connected; choose a session in the picker");
                if (state.show_picker and !state.active) @import("session_picker_ui.zig").openSessionPicker(ctx);
            },
            .reconnecting => |_| {
                state.waiters.cancel("RexDisconnected: command may still be running");
                state.connected = false;
                state.reconnecting = true;
                state.last_error = null;
                message(ctx, "Rex disconnected; reconnecting...");
            },
            .failure => |err| {
                if (state.host.isStopped()) {
                    state.waiters.cancel(@errorName(err));
                    state.connected = false;
                    state.reconnecting = false;
                }
                state.last_error = err;
                if (state.create_after_connect and state.host.isStopped()) {
                    state.create_after_connect = false;
                    @import("session_picker_ui.zig").openRexCreate(ctx, null);
                }
                var buf: [96]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "Rex: {s}; reconnect from picker", .{@errorName(err)}) catch "Rex connection failed";
                message(ctx, text);
            },
            .sessions_changed => @import("session_picker_ui.zig").refreshRexEntries(ctx),
            .view => |event_view| {
                if (state.selected == null or state.selected.? != event_view.request) continue;
                // Pool indices belong to the old layout; never continue its drag
                // against a newly installed server tree.
                @import("input.zig").g_split_drag_branch = 0xFF;
                @atomicStore(i32, &terminal.g_split_drag_active, 0, .seq_cst);
                state.epoch = event_view.epoch;
                const view = event_view.model;
                if (state.staging) |*mgr| mgr.deinit();
                state.staging = null;
                for (&state.streams) |*stream| {
                    if (stream.*) |*s| s.deinit();
                    stream.* = null;
                }
                var info = codec.LayoutInfo{ .tab_count = view.layout.tab_count, .active_tab = view.layout.active_tab, .focused_pane_id = view.layout.focused_pane_id };
                for (view.layout.tabs[0..view.layout.tab_count], 0..) |tab, i| {
                    info.tabs[i] = .{ .node_count = tab.node_count, .root_idx = tab.root_idx, .focused_idx = tab.focused_idx, .title_len = tab.title_len, .title_flags = tab.title_flags, .title = tab.title };
                    for (tab.nodes[0..tab.node_count], 0..) |node, j| info.tabs[i].nodes[j] = .{
                        .tag = if (node.tag == .leaf) .leaf else .branch,
                        .pane_id = node.pane_id,
                        .direction = if (node.direction == .vertical) .vertical else .horizontal,
                        .ratio_x100 = node.ratio_x100,
                        .child_left = node.child_left,
                        .child_right = node.child_right,
                    };
                }
                if (info.tab_count == 0) {
                    message(ctx, "Rex session closed or has no terminal panes");
                    if (state.active) @import("session_picker_ui.zig").switchToDefaultSession(ctx);
                    continue;
                }
                var mgr = TabManager{ .allocator = ctx.allocator, .split_gap_h = ctx.tab_mgr.split_gap_h, .split_gap_v = ctx.tab_mgr.split_gap_v };
                mgr.reconstructFromLayout(&info, @max(1, ctx.grid_rows), @max(1, ctx.grid_cols), ctx.applied_scrollback_lines) catch |err| {
                    mgr.deinit();
                    state.last_error = err;
                    message(ctx, "Rex layout could not be opened");
                    continue;
                };
                state.identities.update(ctx.allocator, view.blocks[0..view.count], &ctx.rex_next_ipc_id) catch |err| {
                    mgr.deinit();
                    state.last_error = err;
                    continue;
                };
                for (0..view.count) |i| {
                    const pane = mgr.findPaneById(@intCast(i + 1)) orelse continue;
                    pane.ipc_id = state.identities.ids[i];
                }
                for (mgr.tabs[0..mgr.count], 0..) |*tab, i| if (tab.*) |*layout| {
                    for (view.layout.tabs[i].nodes[0..view.layout.tabs[i].node_count], 0..) |node, j| {
                        if (node.tag == .branch) layout.pool[j].ratio = node.ratio;
                    }
                    if (view.zoomed[i]) layout.toggleZoom();
                };
                state.last_focus = view.layout.focused_pane_id;
                state.pane_count = view.count;
                state.staging = mgr;
            },
            .output => |output| {
                if (state.selected == null or output.epoch != state.epoch or output.pane == 0 or output.pane > state.pane_count) continue;
                const mgr = if (state.staging) |*m| m else if (state.active) ctx.tab_mgr else continue;
                const pane = mgr.findPaneById(state.identities.ids[output.pane - 1]) orelse continue;
                const slot = &state.streams[output.pane - 1];
                if (slot.* == null) slot.* = .{ .allocator = ctx.allocator, .nonce = output.nonce };
                slot.*.?.push(&pane.engine, output.bytes, ctx.applied_scrollback_lines) catch |err| {
                    state.last_error = err;
                    message(ctx, "Rex snapshot or stream could not be restored");
                    state.selected = null;
                    continue;
                };
                pane.grid_has_frame = slot.*.?.ready;
                if (slot.*.?.exited) |code| pane.stored_exit_code = code;
                if (state.staging != null) {
                    var ready = true;
                    for (state.streams[0..state.pane_count]) |stream| if (stream == null or !stream.?.ready) {
                        ready = false;
                        break;
                    };
                    if (!ready) continue;
                    const sc = ctx.session_client orelse continue;
                    if (!state.active) {
                        @import("session_actions.zig").saveSessionLayout(ctx);
                        sc.detach() catch {
                            message(ctx, "Could not detach the local session");
                            continue;
                        };
                    }
                    sc.rex_host = state.host;
                    sc.rex_epoch = state.epoch;
                    ctx.tab_mgr.reset();
                    ctx.tab_mgr.* = state.staging.?;
                    state.staging = null;
                    state.active = true;
                    state.displayed = state.selected;
                    state.session_id = state.requested_id;
                    state.session_id_len = state.requested_id_len;
                    @import("rex_servers.zig").save(ctx);
                    ctx.last_focus_count = 0;
                    publish.updateGridTopOffset(ctx);
                    const rows: u16 = @intCast(@max(1, @as(i32, ctx.grid_rows) - terminal.g_grid_top_offset - terminal.g_grid_bottom_offset));
                    const cols: u16 = @intCast(@max(1, @as(i32, ctx.grid_cols) - terminal.g_grid_left_offset - terminal.g_grid_right_offset));
                    for (ctx.tab_mgr.tabs[0..ctx.tab_mgr.count]) |*tab| if (tab.*) |*layout| {
                        layout.layout(rows, cols);
                        @import("split_actions.zig").notifyPaneSizes(ctx, layout);
                    };
                    actions.switchActiveTab(ctx);
                }
                actions.g_force_full_redraw = true;
                terminal.c.attyx_mark_all_dirty();
            },
        }
    }
}

test {
    _ = @import("rex_resize_test.zig");
}
