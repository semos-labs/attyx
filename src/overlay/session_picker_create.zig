//! Pure steps for choosing a Rex server before naming a new session.
const std = @import("std");
const picker = @import("session_picker.zig");
const ui = @import("ui.zig");
const panel = @import("panel.zig");

pub const Server = struct {
    index: u8 = 0,
    label: [256]u8 = undefined,
    label_len: u16 = 0,
    name: [64]u8 = undefined,
    name_len: u8 = 0,
};

pub fn choose(state: *picker.SessionPickerState) void {
    state.mode = .choosing_server;
    state.creating_rex = false;
    state.selected = 0;
    state.scroll_offset = 0;
}

pub fn name(state: *picker.SessionPickerState, server: u8) void {
    state.mode = .renaming;
    state.creating_rex = true;
    state.create_server = server;
    state.rename_len = 0;
}

pub fn handleCmd(state: *picker.SessionPickerState, cmd: i32) picker.PickerAction {
    if (state.mode == .choosing_server) {
        switch (cmd) {
            7 => {
                state.mode = .browsing;
                state.selected = state.totalCount() - 1;
                state.adjustScroll();
            },
            8 => {
                if (state.selected < state.server_count)
                    return .{ .create_rex_on = state.servers[state.selected].index };
                state.mode = .connecting;
                state.connection_len = 0;
            },
            11 => if (state.selected < state.server_count) {
                const server = &state.servers[state.selected];
                const label = if (server.name_len > 0) server.name[0..server.name_len] else server.label[0..server.label_len];
                state.rename_len = @intCast(@min(label.len, state.rename_buf.len - 1));
                @memcpy(state.rename_buf[0..state.rename_len], label[0..state.rename_len]);
                state.renaming_server = server.index;
                state.mode = .renaming;
            },
            9 => state.moveUp(),
            10 => state.moveDown(),
            else => {},
        }
    } else {
        switch (cmd) {
            1 => if (state.connection_len > 0) {
                state.connection_len -= 1;
            },
            7 => choose(state),
            8 => if (state.connection_len > 0) {
                return .{ .connect_rex = state.connection_buf[0..state.connection_len] };
            },
            13 => {
                state.connection_len = 0;
            },
            else => {},
        }
    }
    return .none;
}

pub fn render(allocator: std.mem.Allocator, state: *const picker.SessionPickerState, cols: u16, rows: u16, theme: ui.OverlayTheme) !panel.PanelResult {
    var items: [9]ui.Element.MenuItem = undefined;
    for (state.servers[0..state.server_count], 0..) |*server, i|
        items[i] = .{ .label = if (server.name_len > 0) server.name[0..server.name_len] else server.label[0..server.label_len], .hint_text = if (server.name_len > 0) server.label[0..server.label_len] else "" };
    items[state.server_count] = .{ .label = "+ Connect new server..." };
    const children = [_]ui.Element{
        .{ .text = .{ .content = "Create session on:", .wrap = false } },
        .{ .menu = .{
            .items = items[0 .. state.server_count + 1],
            .selected = state.selected,
            .scroll_offset = state.scroll_offset,
            .visible_count = state.visible_rows,
            .selected_style = .{ .bg = theme.selected_bg, .fg = theme.selected_fg },
        } },
        .{ .hint = .{ .content = "↑↓ navigate • enter select • ^R rename • esc back" } },
    };
    return panel.renderPanel(allocator, .{ .title = "New Rex session", .width = .{ .percent = 50 }, .height = .{ .percent = 50 }, .theme = theme }, .{ .box = .{ .children = &children, .direction = .vertical, .fill_width = true } }, cols, rows);
}
