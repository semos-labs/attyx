const std = @import("std");
const ui = @import("ui.zig");
const panel = @import("panel.zig");
const Prompt = @import("../rex/auth.zig").Prompt;

pub const Input = struct {
    id: u64 = 0,
    bytes: [1024]u8 = .{0} ** 1024,
    len: usize = 0,
    pub fn clear(self: *Input) void {
        std.crypto.secureZero(u8, &self.bytes);
        self.len = 0;
        self.id = 0;
    }
    pub fn character(self: *Input, cp: u32) void {
        if (cp < 32 or cp == 127 or cp > 0x10ffff) return;
        var encoded: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &encoded) catch return;
        if (n > self.bytes.len - self.len) return;
        @memcpy(self.bytes[self.len..][0..n], encoded[0..n]);
        self.len += n;
    }
    pub fn backspace(self: *Input) void {
        if (self.len == 0) return;
        var start = self.len - 1;
        while (start > 0 and self.bytes[start] & 0xc0 == 0x80) start -= 1;
        std.crypto.secureZero(u8, self.bytes[start..self.len]);
        self.len = start;
    }
};

pub fn render(a: std.mem.Allocator, prompt: *const Prompt, input: *const Input, cols: u16, rows: u16, theme: ui.OverlayTheme) !panel.PanelResult {
    const count = std.unicode.utf8CountCodepoints(input.bytes[0..input.len]) catch 0;
    const mask = [_]u8{'*'} ** 1024;
    const value = if (prompt.confirm) input.bytes[0..input.len] else mask[0..count];
    const children = [_]ui.Element{
        .{ .text = .{ .content = prompt.message(), .wrap = true } },
        .{ .input = .{ .value = value, .cursor_pos = @intCast(count), .placeholder = if (prompt.confirm) "yes or no" else "password or passphrase" } },
        .{ .hint = .{ .content = "enter submit • esc cancel" } },
    };
    return panel.renderPanel(a, .{
        .title = if (prompt.confirm) "Trust SSH host?" else "SSH authentication",
        .width = .{ .percent = 80 },
        .height = .{ .cells = @min(rows, 16) },
        .theme = theme,
    }, .{ .box = .{ .children = &children, .direction = .vertical } }, cols, rows);
}

test "Rex authentication masks Unicode secrets and clears deleted input" {
    var input = Input{};
    for ("secret") |c| input.character(c);
    input.character('é');
    var prompt = Prompt{ .id = 1, .len = 9, .confirm = false };
    @memcpy(prompt.text[0..9], "Password:");
    const result = try render(std.testing.allocator, &prompt, &input, 100, 30, .{});
    defer std.testing.allocator.free(result.cells);
    var text: [3000]u8 = undefined;
    for (result.cells, 0..) |cell, i| text[i] = std.math.cast(u8, cell.char) orelse ' ';
    try std.testing.expect(std.mem.indexOf(u8, text[0..result.cells.len], "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, text[0..result.cells.len], "*******") != null);
    input.backspace();
    try std.testing.expectEqualStrings("secret", input.bytes[0..input.len]);
    try std.testing.expectEqual(@as(u8, 0), input.bytes[input.len]);
    input.clear();
    try std.testing.expectEqual(@as(usize, 0), input.len);
    try std.testing.expectEqualSlices(u8, &(.{0} ** 1024), &input.bytes);
}
