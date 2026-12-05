const std = @import("std");
const attyx = @import("attyx");
const ui = @import("rex_ui.zig");
const Ctx = @import("../terminal.zig").PtyThreadCtx;
const saved = attyx.rex_saved;
const picker = attyx.overlay_session_picker;

pub fn save(ctx: *Ctx) void {
    saveChecked(ctx) catch |err| {
        @import("../../logging/log.zig").warn("rex", "Could not save connections: {s}", .{@errorName(err)});
    };
}

fn saveChecked(ctx: *Ctx) !void {
    var entries: [saved.max_servers]saved.Entry = undefined;
    var count: usize = 0;
    for (ctx.rex_servers) |server| if (server) |s| {
        if (!s.connected and !s.remembered) continue;
        entries[count] = .{ .endpoint = s.host.socket, .session = s.session_id[0..s.session_id_len], .name = s.server_name[0..s.server_name_len] };
        count += 1;
    };
    var path: [1024]u8 = undefined;
    const filename = @import("../session_connect.zig").statePath(&path, "rex{s}.json") orelse return error.StateDirectoryUnavailable;
    try saved.write(ctx.allocator, filename, .{ .servers = entries[0..count], .active = if (ctx.rex) |s| if (s.active or s.restore_session or s.selected != null) s.host.socket else null else null });
}

pub fn restore(ctx: *Ctx) void {
    if (ctx.session_client == null) return;
    var path: [1024]u8 = undefined;
    const filename = @import("../session_connect.zig").statePath(&path, "rex{s}.json") orelse return;
    var file = saved.read(ctx.allocator, filename) catch |err| {
        if (err != error.FileNotFound) ui.message(ctx, "Saved Rex connections could not be loaded");
        return;
    };
    defer file.deinit();
    var active: ?*ui.State = null;
    for (file.value.servers) |entry| {
        const state = add(ctx, entry.endpoint, false) catch continue;
        state.remembered = true;
        @memcpy(state.server_name[0..entry.name.len], entry.name);
        state.server_name_len = @intCast(entry.name.len);
        @memcpy(state.session_id[0..entry.session.len], entry.session);
        state.session_id_len = @intCast(entry.session.len);
        if (file.value.active) |endpoint| if (std.mem.eql(u8, entry.endpoint, endpoint)) {
            active = state;
            state.restore_session = entry.session.len != 0;
        };
    }
    ctx.rex = active orelse ctx.rex;
}

pub fn add(ctx: *Ctx, path: []const u8, show_picker: bool) !*ui.State {
    for (ctx.rex_servers) |server| if (server) |state| {
        if (!std.mem.eql(u8, state.host.socket, path)) continue;
        if (state.host.isStopped()) {
            if (state.active) {
                @import("session_picker_ui.zig").switchToDefaultSession(ctx);
                if (state.active) return error.LocalSessionAttachFailed;
            }
            const host = try attyx.rex_host.Host.start(ctx.allocator, path);
            state.host.deinit();
            state.host = host;
            state.connected = false;
            state.last_error = null;
        }
        state.show_picker = show_picker;
        try activate(ctx, state);
        return state;
    };
    const slot = for (ctx.rex_servers, 0..) |entry, i| {
        if (entry == null) break i;
    } else return error.TooManyRexServers;
    const host = try attyx.rex_host.Host.start(ctx.allocator, path);
    errdefer host.deinit();
    const state = try ctx.allocator.create(ui.State);
    errdefer ctx.allocator.destroy(state);
    state.* = .{ .host = host, .show_picker = show_picker, .server_index = @intCast(slot) };
    try activate(ctx, state);
    ctx.rex_servers[slot] = state;
    return state;
}

pub fn activate(ctx: *Ctx, state: *ui.State) !void {
    if (ctx.rex == state) return;
    if (ctx.rex) |old| {
        old.create_after_connect = false;
        if (old.auth_input.id != 0) {
            old.auth_input.clear();
            @import("session_picker_ui.zig").closeSessionPicker(ctx);
        }
        if (old.active) {
            @import("session_picker_ui.zig").switchToDefaultSession(ctx);
            if (old.active) return error.LocalSessionAttachFailed;
        }
    }
    ctx.rex = state;
}

pub fn select(ctx: *Ctx, index: u8, id: []const u8) void {
    if (index >= ctx.rex_servers.len) return;
    const state = ctx.rex_servers[index] orelse return;
    _ = add(ctx, state.host.socket, id.len == 0) catch |err| {
        ui.message(ctx, @errorName(err));
        return;
    };
    if (id.len != 0) ui.select(ctx, id) else if (state.connected) @import("session_picker_ui.zig").openSessionPicker(ctx);
}

pub fn background(ctx: *Ctx) void {
    for (ctx.rex_servers) |server| if (server) |s| {
        if (ctx.rex == s) continue;
        while (s.host.nextEvent()) |event| {
            defer s.host.freeEvent(event);
            switch (event) {
                .connected => {
                    s.connected = true;
                    s.reconnecting = false;
                    s.last_error = null;
                    s.remembered = true;
                    save(ctx);
                    @import("session_picker_ui.zig").refreshRexEntries(ctx);
                },
                .request_failed => |failure| s.last_error = failure.err,
                .failure => |err| {
                    s.last_error = err;
                    if (s.host.isStopped()) s.connected = false;
                },
                .reconnecting => {
                    s.connected = false;
                    s.reconnecting = true;
                },
                .sessions_changed => @import("session_picker_ui.zig").refreshRexEntries(ctx),
                else => {},
            }
        }
    };
}

pub fn appendEntries(ctx: *Ctx, state: *picker.SessionPickerState, count: *u8) void {
    state.server_count = 0;
    for (ctx.rex_servers) |server| if (server) |s| {
        const entry = &state.servers[state.server_count];
        entry.* = .{ .index = s.server_index, .label_len = @intCast(@min(s.host.socket.len, entry.label.len)) };
        @memcpy(entry.label[0..entry.label_len], s.host.socket[0..entry.label_len]);
        entry.name_len = s.server_name_len;
        @memcpy(entry.name[0..entry.name_len], s.server_name[0..entry.name_len]);
        state.server_count += 1;
    };
    for (ctx.rex_servers) |server| if (server) |s| {
        if (state.move_mode and ctx.rex != s) continue;
        var sessions: [32]attyx.rex_host.Session = undefined;
        const n = s.host.copySessions(&sessions);
        const label = if (s.server_name_len > 0) s.server_name[0..s.server_name_len] else s.host.socket;
        if (n == 0) {
            if (count.* == picker.max_entries) return;
            const entry = &state.entries[count.*];
            entry.* = .{ .rex = true, .rex_server = s.server_index, .name_len = @intCast(@min(label.len, 64)) };
            @memcpy(entry.name[0..entry.name_len], label[0..entry.name_len]);
            count.* += 1;
        }
        for (sessions[0..n]) |session| {
            if (count.* == picker.max_entries) return;
            const entry = &state.entries[count.*];
            entry.* = .{ .rex = true, .rex_server = s.server_index, .alive = true, .name_len = session.label_len };
            @memcpy(entry.name[0..entry.name_len], session.label[0..entry.name_len]);
            entry.rex_id = session.id.id;
            entry.rex_id_len = session.id.len;
            entry.rex_active = s.active and std.mem.eql(u8, session.id.name(), s.session_id[0..s.session_id_len]);
            const host = if (s.server_name_len == 0 and std.mem.startsWith(u8, label, "ssh://")) label[6 .. std.mem.indexOfScalarPos(u8, label, 6, '/') orelse label.len] else label;
            entry.rex_host_len = @intCast(@min(host.len, entry.rex_host.len));
            @memcpy(entry.rex_host[0..entry.rex_host_len], host[0..entry.rex_host_len]);
            count.* += 1;
        }
    };
}

/// Rename the local server label without changing endpoints or active sessions.
pub fn rename(ctx: *Ctx, endpoint: []const u8, name: []const u8) !void {
    try saved.validateName(name);
    const path = if (std.mem.startsWith(u8, endpoint, "unix://")) endpoint[7..] else endpoint;
    for (ctx.rex_servers) |server| if (server) |state| {
        if (!std.mem.eql(u8, state.host.socket, path)) continue;
        const old_name = state.server_name;
        const old_len = state.server_name_len;
        const old_remembered = state.remembered;
        @memcpy(state.server_name[0..name.len], name);
        state.server_name_len = @intCast(name.len);
        state.remembered = true;
        errdefer {
            state.server_name = old_name;
            state.server_name_len = old_len;
            state.remembered = old_remembered;
        }
        try saveChecked(ctx);
        @import("session_picker_ui.zig").refreshRexEntries(ctx);
        return;
    };
    return error.RexServerNotFound;
}

pub fn forget(ctx: *Ctx, endpoint: []const u8) !void {
    const path = if (std.mem.startsWith(u8, endpoint, "unix://")) endpoint[7..] else endpoint;
    for (&ctx.rex_servers) |*slot| if (slot.*) |state| {
        if (!std.mem.eql(u8, state.host.socket, path)) continue;
        if (state.active) {
            @import("session_picker_ui.zig").switchToDefaultSession(ctx);
            if (state.active) return error.LocalSessionAttachFailed;
        }
        if (ctx.rex == state) ctx.rex = null;
        ui.destroy(ctx, state);
        slot.* = null;
        save(ctx);
        return;
    };
    return error.InvalidRexServer;
}
