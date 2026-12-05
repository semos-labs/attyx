const grid = @import("../term/grid.zig");
const State = @import("../term/state.zig").TerminalState;

/// Remote snapshots carry their own palette; local engines retain the app theme.
pub fn cell(source: grid.Cell, state: *const State) grid.Cell {
    if (!state.use_terminal_colors) return source;
    var result = source;
    result.style.fg = resolve(source.style.fg, state, false);
    result.style.bg = resolve(source.style.bg, state, true);
    return result;
}

fn resolve(color: grid.Color, state: *const State, background: bool) grid.Color {
    return switch (color) {
        .default => .{ .rgb = if (background) state.theme_colors.bg else state.theme_colors.fg },
        .ansi, .palette => |n| if (state.theme_colors.palette[n]) |rgb| .{ .rgb = rgb } else color,
        .rgb => color,
    };
}

test "rex colors use the remote defaults and full palette without changing local cells" {
    const std = @import("std");
    var engine = try @import("../term/engine.zig").Engine.init(std.testing.allocator, 2, 2, 0);
    defer engine.deinit();
    const source = grid.Cell{ .char = 'x', .style = .{ .fg = .{ .palette = 255 }, .bg = .default, .bold = true } };
    try std.testing.expectEqualDeep(source, cell(source, &engine.state));
    engine.state.use_terminal_colors = true;
    engine.state.theme_colors.palette[255] = .{ .r = 12, .g = 34, .b = 56 };
    engine.state.theme_colors.bg = .{ .r = 1, .g = 2, .b = 3 };
    const resolved = cell(source, &engine.state);
    try std.testing.expectEqualDeep(engine.state.theme_colors.palette[255].?, resolved.style.fg.rgb);
    try std.testing.expectEqualDeep(engine.state.theme_colors.bg, resolved.style.bg.rgb);
    try std.testing.expect(resolved.style.bold and resolved.char == 'x');
}
