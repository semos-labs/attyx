const std = @import("std");
const terminal = @import("../terminal.zig");
const input = @import("input.zig");
const c = terminal.c;
extern var g_bracketed_paste: c_int;

/// Clipboard input follows the same picker focus as typed text, before terminal
/// bracketed-paste framing or popup routing is applied.
pub fn paste(data: []const u8) void {
    if (terminal.g_session_picker_active != 0 or terminal.g_command_palette_active != 0 or
        terminal.g_theme_picker_active != 0 or terminal.g_tab_picker_active != 0 or
        terminal.g_agent_dashboard_active != 0)
    {
        const view = std.unicode.Utf8View.init(data) catch return;
        var iter = view.iterator();
        var count: usize = 0;
        while (iter.nextCodepoint()) |cp| {
            if (cp < 0x20 or cp == 0x7f) continue;
            input.pickerInsertChar(cp);
            count += 1;
            if (count == input.g_picker_char_ring.len) break;
        }
        return;
    }

    const send: *const fn ([*]const u8, c_int) void = if (c.g_popup_active != 0) input.popupSendInput else input.sendInput;
    if (g_bracketed_paste != 0) send("\x1b[200~", 6);
    send(data.ptr, @intCast(data.len));
    if (g_bracketed_paste != 0) send("\x1b[201~", 6);
}

test "clipboard paste respects picker focus, long Rex endpoints and terminal framing" {
    const picker = @import("attyx").overlay_session_picker;
    const fds = try std.posix.pipe2(.{ .NONBLOCK = true });
    defer std.posix.close(fds[0]);
    defer std.posix.close(fds[1]);
    const old_fd = terminal.g_pty_master;
    const old_picker = terminal.g_session_picker_active;
    const old_bracketed = g_bracketed_paste;
    const old_popup = c.g_popup_active;
    terminal.g_pty_master = fds[1];
    terminal.g_session_picker_active = 1;
    g_bracketed_paste = 1;
    c.g_popup_active = 1;
    input.g_picker_char_read = 0;
    input.g_picker_char_write = 0;
    defer {
        terminal.g_pty_master = old_fd;
        terminal.g_session_picker_active = old_picker;
        g_bracketed_paste = old_bracketed;
        c.g_popup_active = old_popup;
        input.g_picker_char_read = 0;
        input.g_picker_char_write = 0;
    }
    const endpoint = "ssh://attyx-rex-ubuntu/tmp/rex.sock";
    paste(endpoint ++ "\r\n");
    var state = picker.SessionPickerState{ .mode = .connecting };
    while (input.g_picker_char_read != input.g_picker_char_write) {
        _ = state.handleChar(input.g_picker_char_ring[input.g_picker_char_read % input.g_picker_char_ring.len]);
        input.g_picker_char_read +%= 1;
    }
    try std.testing.expectEqualStrings(endpoint, state.connection_buf[0..state.connection_len]);
    try std.testing.expectEqual(picker.PickerMode.connecting, state.mode);
    var buf: [1024]u8 = undefined;
    try std.testing.expectError(error.WouldBlock, std.posix.read(fds[0], &buf));

    // A full endpoint must survive one queued paste, including ring wraparound.
    input.g_picker_char_read = std.math.maxInt(u32) - 100;
    input.g_picker_char_write = input.g_picker_char_read;
    paste("a" ** 256);
    try std.testing.expectEqual(@as(u32, 256), input.g_picker_char_write -% input.g_picker_char_read);
    state.connection_len = 0;
    while (input.g_picker_char_read != input.g_picker_char_write) {
        _ = state.handleChar(input.g_picker_char_ring[input.g_picker_char_read % input.g_picker_char_ring.len]);
        input.g_picker_char_read +%= 1;
    }
    try std.testing.expectEqualStrings("a" ** 256, state.connection_buf[0..state.connection_len]);

    paste("\xff");
    try std.testing.expectEqual(input.g_picker_char_read, input.g_picker_char_write);
    paste("\t\n\x1b\x7fé");
    try std.testing.expectEqual(@as(u32, 1), input.g_picker_char_write -% input.g_picker_char_read);
    try std.testing.expectEqual(@as(u32, 'é'), input.g_picker_char_ring[input.g_picker_char_read % input.g_picker_char_ring.len]);
    input.g_picker_char_read = input.g_picker_char_write;
    paste("b" ** 600);
    try std.testing.expectEqual(@as(u32, input.g_picker_char_ring.len), input.g_picker_char_write -% input.g_picker_char_read);
    try std.testing.expectError(error.WouldBlock, std.posix.read(fds[0], &buf));

    terminal.g_session_picker_active = 0;
    c.g_popup_active = 0;
    paste("hello\n");
    const n = try std.posix.read(fds[0], &buf);
    try std.testing.expectEqualStrings("\x1b[200~hello\n\x1b[201~", buf[0..n]);
    g_bracketed_paste = 0;
    paste("plain");
    const plain_n = try std.posix.read(fds[0], &buf);
    try std.testing.expectEqualStrings("plain", buf[0..plain_n]);
}
