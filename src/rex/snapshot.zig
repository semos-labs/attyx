//! Native decoder for Ghostty snapshot v1, as used by rex.data.terminal.v1.
//! Decodes into a fresh engine: callers commit it only after FINISH validates.
const std = @import("std");
const Engine = @import("../term/engine.zig").Engine;
const State = @import("../term/state.zig").TerminalState;
const Reader = @import("reader.zig").Reader;
const page = @import("snapshot_page.zig");

pub const max_bytes = 128 * 1024 * 1024;
pub const Result = struct { engine: Engine, consumed: usize };

const Screen = struct {
    present: bool = false,
    pages: std.ArrayListUnmanaged(page.Page) = .{},
    history: std.ArrayListUnmanaged(page.Page) = .{},
    header: []const u8 = &.{},
    link: u32 = 0,
    saved: ?@import("../term/state.zig").SavedCursor = null,
    history_seen: bool = false,

    fn deinit(self: *Screen, a: std.mem.Allocator) void {
        for (self.pages.items) |p| p.deinit();
        for (self.history.items) |p| p.deinit();
        self.pages.deinit(a);
        self.history.deinit(a);
    }
};

/// Returns null until a complete snapshot is available, without allocating.
pub fn completeLength(bytes: []const u8) !?usize {
    var scanner = Scanner{};
    return scanner.scan(bytes);
}

pub const Scanner = struct {
    offset: usize = 0,

    pub fn scan(self: *Scanner, bytes: []const u8) !?usize {
        if (self.offset == 0) {
            if (bytes.len < 10) return null;
            if (!std.mem.eql(u8, bytes[0..10], "GHOSTSNP\x01\x00")) return error.UnsupportedSnapshot;
            self.offset = 10;
        }
        if (bytes.len < self.offset) return error.InvalidSnapshot;
        while (bytes.len - self.offset >= 10) {
            const h = bytes[self.offset..][0..10];
            const len = std.mem.readInt(u32, h[2..6], .little);
            if (len > max_bytes - self.offset - 10) return error.SnapshotTooLarge;
            const end = self.offset + 10 + len;
            if (end > bytes.len) return null;
            var crc = std.hash.crc.Crc32Iscsi.init();
            crc.update(h[0..6]);
            crc.update(bytes[self.offset + 10 .. end]);
            if (crc.final() != std.mem.readInt(u32, h[6..10], .little)) return error.SnapshotChecksum;
            if (std.mem.readInt(u16, h[0..2], .little) == 6) return end;
            self.offset = end;
            if (self.offset > max_bytes - 10) return error.SnapshotTooLarge;
        }
        return null;
    }
};

// Bound expanded storage independently of the compact wire representation.
pub const max_cells: usize = 4 * 1024 * 1024;

pub fn decode(a: std.mem.Allocator, bytes: []const u8, scrollback: usize) !Result {
    const end = try completeLength(bytes) orelse return error.TruncatedSnapshot;
    var r = Reader{ .bytes = bytes[10..end] };
    var engine: ?Engine = null;
    errdefer if (engine) |*e| e.deinit();
    var graphics = @import("snapshot_graphics.zig").Decoder{ .allocator = a };
    defer graphics.deinit();
    var screens: [2]Screen = .{ .{}, .{} };
    defer for (&screens) |*screen| screen.deinit(a);
    var expected_screens: u16 = 0;
    var active: u16 = 0;
    var current: u16 = 0;
    var remaining: u32 = 0;
    var ready = false;
    var continuation = false;
    var decoded_cells: usize = 0;
    while (r.offset < r.bytes.len) {
        const tag = try r.int(u16);
        const len = try r.int(u32);
        _ = try r.int(u32);
        const payload = try r.take(len);
        var p = Reader{ .bytes = payload };
        if (tag != 3 and tag >= 1 and tag <= 7 and remaining != 0) return error.InvalidSnapshot;
        switch (tag) {
            1 => {
                if (engine != null) return error.InvalidSnapshot;
                const h = try p.take(103);
                const cols = std.mem.readInt(u16, h[0..2], .little);
                const rows = std.mem.readInt(u16, h[2..4], .little);
                if (cols == 0 or cols > 4096 or rows == 0 or rows > 256) return error.UnsupportedDimensions;
                active = std.mem.readInt(u16, h[21..23], .little);
                expected_screens = std.mem.readInt(u16, h[23..25], .little);
                if (active > 1 or expected_screens < 1 or expected_screens > 2 or active >= expected_screens) return error.InvalidSnapshot;
                engine = try Engine.init(a, rows, cols, @min(scrollback, max_cells / cols - rows));
                const s = &engine.?.state;
                s.use_terminal_colors = true;
                s.scroll_top = std.mem.readInt(u16, h[12..14], .little);
                s.scroll_bottom = std.mem.readInt(u16, h[14..16], .little);
                if (s.scroll_top > s.scroll_bottom or s.scroll_bottom >= rows) return error.InvalidSnapshot;
                const modes = std.mem.readInt(u64, h[39..47], .little);
                s.auto_wrap = modes & (1 << 9) != 0;
                s.cursor_keys_app = modes & (1 << 4) != 0;
                s.cursor_visible = modes & (1 << 13) != 0;
                s.keypad_app_mode = modes & (1 << 17) != 0;
                s.bracketed_paste = modes & (@as(u64, 1) << 36) != 0;
                s.synchronized_output = modes & (@as(u64, 1) << 37) != 0;
                s.mouse_sgr = h[35] == 2;
                s.mouse_tracking = switch (h[34]) {
                    0 => .off,
                    1, 2 => .x10,
                    3 => .button_event,
                    4 => .any_event,
                    else => return error.InvalidSnapshot,
                };
                if (dynamicColor(h[63..71])) |v| s.theme_colors.bg = v;
                if (dynamicColor(h[71..79])) |v| s.theme_colors.fg = v;
                s.theme_colors.cursor = dynamicColor(h[79..87]);
                _ = try p.take((@as(usize, cols) + 7) / 8);
                const palette = try p.take(768);
                for (0..256) |i| s.theme_colors.palette[i] = rgb(palette[i * 3 ..][0..3]);
                s.default_theme_colors = s.theme_colors;
                s.default_theme_colors.bg = if (h[63] == 1) rgb(h[64..67]) else s.theme_colors.bg;
                s.default_theme_colors.fg = if (h[71] == 1) rgb(h[72..75]) else s.theme_colors.fg;
                const mask = try p.take(32);
                for (0..256) |i| {
                    if (mask[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0) {
                        const value = rgb(try p.take(3));
                        s.theme_colors.palette[i] = value;
                    }
                }
                s.working_directory = try a.dupe(u8, try p.string());
                s.title = try a.dupe(u8, try p.string());
                try p.end();
            },
            2 => {
                if (engine == null or ready or continuation) return error.InvalidSnapshot;
                const h = try p.take(53);
                current = std.mem.readInt(u16, h[0..2], .little);
                if (current > 1 or screens[current].present) return error.InvalidSnapshot;
                remaining = std.mem.readInt(u16, h[2..4], .little);
                if (remaining == 0) return error.InvalidSnapshot;
                const s = &screens[current];
                s.present = true;
                s.header = h;
                if (h[52] > 1) return error.InvalidSnapshot;
                if (h[52] == 1) {
                    const x = try p.int(u16);
                    const y = try p.int(u16);
                    const pen = try page.style(&p);
                    _ = try p.take(3);
                    if (x >= engine.?.state.ring.cols or y >= engine.?.state.ring.screen_rows) return error.InvalidSnapshot;
                    s.saved = .{ .cursor = .{ .col = x, .row = y }, .pen = pen, .scroll_top = engine.?.state.scroll_top, .scroll_bottom = engine.?.state.scroll_bottom };
                }
                s.link = try page.hyperlink(&p, &engine.?.state, true);
                try p.end();
            },
            3 => {
                if (engine == null or remaining == 0) return error.InvalidSnapshot;
                if (payload.len < 4) return error.InvalidSnapshot;
                const cells = @as(usize, std.mem.readInt(u16, payload[0..2], .little)) * std.mem.readInt(u16, payload[2..4], .little);
                if (cells > max_cells - decoded_cells) return error.SnapshotTooLarge;
                decoded_cells += cells;
                const decoded = try page.decode(payload, &engine.?.state);
                errdefer decoded.deinit();
                const list = if (ready) &screens[current].history else &screens[current].pages;
                try list.append(a, decoded);
                remaining -= 1;
            },
            4 => {
                if (!ready) return error.InvalidSnapshot;
                current = try p.int(u16);
                if (current > 1 or !screens[current].present or screens[current].history_seen) return error.InvalidSnapshot;
                screens[current].history_seen = true;
                remaining = try p.int(u32);
                if (remaining > 65536) return error.SnapshotTooLarge;
                try p.end();
            },
            5 => {
                if (ready or !continuation or len != 0) return error.InvalidSnapshot;
                if (@as(u16, @intFromBool(screens[0].present)) + @as(u16, @intFromBool(screens[1].present)) != expected_screens) return error.InvalidSnapshot;
                ready = true;
            },
            6 => {
                if (!ready or len != 0) return error.InvalidSnapshot;
                for (screens) |s| if (s.present and !s.history_seen) return error.InvalidSnapshot;
            },
            7 => {
                if (engine == null or ready or continuation or len > 65536) return error.InvalidSnapshot;
                continuation = true;
                for (payload) |b| {
                    if (engine.?.parser.next(b) != null) return error.InvalidContinuation;
                }
                if (len > 0 and engine.?.parser.state == .ground and engine.?.parser.utf8_needed == 0) return error.InvalidContinuation;
            },
            8 => {
                const key = try p.int(u16);
                if (engine == null or ready or remaining != 0 or key > 1 or !screens[key].present) return error.InvalidSnapshot;
                try graphics.storage(payload, screens[key].pages.items, engine.?.state.ring.screen_rows);
            },
            9 => {
                if (!ready) return error.InvalidSnapshot;
                try graphics.payload(payload);
            },
            10 => {
                const key = try p.int(u16);
                if (!ready or key > 1 or screens[key].history.items.len == 0) return error.InvalidSnapshot;
                var rows: i32 = 0;
                for (screens[key].pages.items) |pg| rows += @intCast(pg.wrapped.len);
                for (screens[key].history.items) |pg| rows += @intCast(pg.wrapped.len);
                const history = screens[key].history.items;
                try graphics.history(payload, history[history.len - 1], @as(i32, @intCast(engine.?.state.ring.screen_rows)) - rows);
            },
            else => {},
        }
    }
    if (engine == null or !screens[0].present) return error.InvalidSnapshot;
    const s = &engine.?.state;
    // HISTORY pages arrive newest first; rows within each page are oldest first.
    var i = screens[0].history.items.len;
    var writer = @import("snapshot_rows.zig").Writer{ .state = s };
    while (i > 0) {
        i -= 1;
        writer.append(screens[0].history.items[i]);
    }
    for (screens[0].pages.items) |pg| writer.append(pg);
    if (writer.rows < s.ring.screen_rows) return error.InvalidSnapshot;
    try restoreCursor(s, screens[0]);
    if (active == 1) {
        s.apply(.enter_alt_screen);
        var row_index: usize = 0;
        for (screens[1].pages.items) |pg| {
            if (pg.cols != s.ring.cols or row_index + pg.wrapped.len > s.ring.screen_rows) return error.InvalidSnapshot;
            for (pg.wrapped, 0..) |wrapped, row| {
                @memcpy(s.ring.getScreenRowMut(row_index), pg.cells[row * s.ring.cols ..][0..s.ring.cols]);
                s.ring.setScreenWrapped(row_index, wrapped);
                row_index += 1;
            }
        }
        if (row_index != s.ring.screen_rows) return error.InvalidSnapshot;
        try restoreCursor(s, screens[1]);
    } else if (screens[1].present) {
        var offset: usize = 0;
        for (screens[1].pages.items) |pg| {
            if (pg.cols != s.ring.cols or offset + pg.cells.len > s.inactive_grid.cells.len) return error.InvalidSnapshot;
            @memcpy(s.inactive_grid.cells[offset..][0..pg.cells.len], pg.cells);
            offset += pg.cells.len;
        }
        try restoreCursor(s, screens[1]);
        s.inactive_cursor = s.cursor;
        s.inactive_pen = s.pen;
        s.inactive_pen_link_id = s.pen_link_id;
        s.inactive_saved_cursor = s.saved_cursor;
        try restoreCursor(s, screens[0]);
    }
    try graphics.finish();
    if (graphics.stores[0] != null or graphics.stores[1] != null) {
        const Store = @import("../term/graphics_store.zig").GraphicsStore;
        for (&graphics.stores) |*slot| if (slot.* == null) {
            const store = try a.create(Store);
            store.* = Store.init(a);
            slot.* = store;
        };
        if (s.graphics_store) |store| {
            store.deinit();
            a.destroy(store);
        }
        s.graphics_store = graphics.stores[active];
        s.inactive_graphics_store = graphics.stores[1 - active];
        graphics.stores = .{ null, null };
    }
    s.dirty.markAll(s.ring.screen_rows);
    return .{ .engine = engine.?, .consumed = end };
}

fn restoreCursor(s: *State, screen: Screen) !void {
    const h = screen.header;
    s.cursor.col = std.mem.readInt(u16, h[12..14], .little);
    s.cursor.row = std.mem.readInt(u16, h[14..16], .little);
    if (s.cursor.col >= s.ring.cols or s.cursor.row >= s.ring.screen_rows) return error.InvalidSnapshot;
    var pen = Reader{ .bytes = h[18..34] };
    s.pen = try page.style(&pen);
    s.pen_link_id = screen.link;
    s.saved_cursor = screen.saved;
    s.wrap_next = h[17] & 1 != 0;
    s.cursor_shape = switch (h[16]) {
        0 => .steady_bar,
        1, 3 => .steady_block,
        2 => .steady_underline,
        else => return error.InvalidSnapshot,
    };
    if (h[41] > 7) return error.InvalidSnapshot;
    s.kitty_kbd_stack_len = @intCast(h[41] + 1);
    for (h[42..50], 0..) |flags, j| {
        if (flags > 31) return error.InvalidSnapshot;
        s.kitty_kbd_flags[j] = @intCast(flags);
    }
}

fn rgb(b: []const u8) @import("../term/grid.zig").Color.Rgb {
    return .{ .r = b[0], .g = b[1], .b = b[2] };
}

fn dynamicColor(b: []const u8) ?@import("../term/grid.zig").Color.Rgb {
    return if (b[4] == 1) rgb(b[5..8]) else if (b[0] == 1) rgb(b[1..4]) else null;
}
