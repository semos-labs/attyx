//! Continue the picker creation flow once a Rex connection is ready.
const std = @import("std");
const ui = @import("rex_ui.zig");
const picker = @import("session_picker_ui.zig");
const Ctx = @import("../terminal.zig").PtyThreadCtx;

pub fn connect(ctx: *Ctx, endpoint: []const u8) !void {
    if (ctx.session_client == null) return error.SessionsNotEnabled;
    const path = if (std.mem.startsWith(u8, endpoint, "unix://")) endpoint[7..] else endpoint;
    const state = try @import("rex_servers.zig").add(ctx, path, false);
    picker.closeSessionPicker(ctx);
    state.create_after_connect = true;
    if (state.connected) ready(ctx, state) else ui.message(ctx, "Connecting to Rex...");
}

pub fn ready(ctx: *Ctx, state: *ui.State) void {
    state.create_after_connect = false;
    picker.openRexCreate(ctx, state.server_index);
}
