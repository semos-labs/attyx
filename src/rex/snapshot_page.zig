const std = @import("std");
const grid = @import("../term/grid.zig");
const read = @import("reader.zig");
const Reader = read.Reader;
const State = @import("../term/state.zig").TerminalState;

pub fn color(r: *Reader) !grid.Color {
    const b = try r.take(4);
    return switch (b[0]) {
        0 => if (b[1] == 0 and b[2] == 0 and b[3] == 0) .default else error.InvalidSnapshot,
        1 => if (b[2] == 0 and b[3] == 0) .{ .palette = b[1] } else error.InvalidSnapshot,
        2 => .{ .rgb = .{ .r = b[1], .g = b[2], .b = b[3] } },
        else => error.InvalidSnapshot,
    };
}

pub fn style(r: *Reader) !grid.Style {
    const fg = try color(r);
    const bg = try color(r);
    _ = try color(r);
    const flags = try r.int(u16);
    if (flags & 0xf800 != 0 or (flags >> 8) > 5 or try r.int(u16) != 0) return error.InvalidSnapshot;
    return .{ .fg = fg, .bg = bg, .bold = flags & 1 != 0, .italic = flags & 2 != 0, .dim = flags & 4 != 0, .reverse = flags & 16 != 0, .strikethrough = flags & 64 != 0, .underline = flags >> 8 != 0 };
}

pub fn hyperlink(r: *Reader, state: *State, allow_none: bool) !u32 {
    switch (try r.int(u8)) {
        0 => return if (allow_none) 0 else error.InvalidSnapshot,
        1 => {
            _ = try r.int(u32);
        },
        2 => {
            _ = try r.string();
        },
        else => return error.InvalidSnapshot,
    }
    const uri = try r.string();
    if (!std.unicode.utf8ValidateSlice(uri)) return error.InvalidSnapshot;
    const copy = try state.ring.allocator.dupe(u8, uri);
    errdefer state.ring.allocator.free(copy);
    try state.link_uris.append(state.ring.allocator, copy);
    state.next_link_id = @intCast(state.link_uris.items.len + 1);
    return @intCast(state.link_uris.items.len);
}

pub const Page = struct {
    cols: usize,
    cells: []grid.Cell,
    wrapped: []bool,
    allocator: std.mem.Allocator,

    pub fn deinit(self: Page) void {
        self.allocator.free(self.cells);
        self.allocator.free(self.wrapped);
    }
};

pub fn decode(bytes: []const u8, state: *State) !Page {
    var r = Reader{ .bytes = bytes };
    const cols = try r.int(u16);
    const rows = try r.int(u16);
    if (cols == 0 or cols > 4096 or rows == 0 or rows > 4096) return error.InvalidSnapshot;
    const style_count = try r.int(u16);
    const link_count = try r.int(u16);
    _ = try r.take(12); // Source allocator capacities are not part of Attyx state.
    const a = state.ring.allocator;
    var styles = std.AutoHashMap(u16, grid.Style).init(a);
    defer styles.deinit();
    var links = std.AutoHashMap(u16, u32).init(a);
    defer links.deinit();
    for (0..style_count) |_| {
        const id = try r.int(u16);
        if (id == 0 or styles.contains(id)) return error.InvalidSnapshot;
        try styles.put(id, try style(&r));
    }
    for (0..link_count) |_| {
        const id = try r.int(u16);
        if (id == 0 or links.contains(id)) return error.InvalidSnapshot;
        try links.put(id, try hyperlink(&r, state, false));
    }
    const cells = try a.alloc(grid.Cell, @as(usize, rows) * cols);
    errdefer a.free(cells);
    @memset(cells, .{});
    const wrapped = try a.alloc(bool, rows);
    errdefer a.free(wrapped);
    for (0..rows) |row| {
        const flags = try r.int(u8);
        if (flags & 0xc0 != 0 or (flags >> 2) & 3 == 3) return error.InvalidSnapshot;
        wrapped[row] = flags & 1 != 0;
        const count = try r.int(u16);
        if (count > cols) return error.InvalidSnapshot;
        for (0..count) |col| {
            const cell = &cells[row * cols + col];
            const width = (flags >> 4) & 3;
            if (width < 2) {
                cell.char = try read.scalar(if (width == 0) try r.int(u8) else try r.int(u16));
                if (cell.char == 0) cell.char = ' ';
            } else {
                const word: u64 = if (width == 2) try r.int(u32) else try r.int(u64);
                const kind = word & 3;
                const content: u32 = @intCast((word >> 2) & 0xffffff);
                const sid: u16 = @truncate(word >> 26);
                if (sid != 0) cell.style = styles.get(sid) orelse return error.InvalidSnapshot;
                switch (kind) {
                    0, 1 => cell.char = try read.scalar(content),
                    2 => {
                        if (content > 255) return error.InvalidSnapshot;
                        cell.style.bg = .{ .palette = @intCast(content) };
                    },
                    3 => cell.style.bg = .{ .rgb = .{ .r = @truncate(content), .g = @truncate(content >> 8), .b = @truncate(content >> 16) } },
                    else => unreachable,
                }
                const cell_width = (word >> 42) & 3;
                if (cell.char == 0) cell.char = ' ';
                if (cell_width == 2) cell.char = 0;
                if (cell_width == 3) cell.char = ' ';
                const lid: u16 = @truncate(word >> 48);
                if (((word >> 45) & 1 != 0) != (lid != 0)) return error.InvalidSnapshot;
                if (lid != 0) cell.link_id = links.get(lid) orelse return error.InvalidSnapshot;
            }
        }
    }
    const graphemes = try r.int(u32);
    if (graphemes > cells.len) return error.InvalidSnapshot;
    for (0..graphemes) |_| {
        const row = try r.int(u16);
        const col = try r.int(u16);
        const count = try r.int(u16);
        if (row >= rows or col >= cols or count == 0) return error.InvalidSnapshot;
        for (0..count) |i| {
            const cp = try read.scalar(try r.int(u32));
            if (i < 2) cells[@as(usize, row) * cols + col].combining[i] = cp;
        }
    }
    try r.end();
    return .{ .cols = cols, .cells = cells, .wrapped = wrapped, .allocator = a };
}
