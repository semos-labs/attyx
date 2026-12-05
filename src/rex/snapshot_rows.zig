const grid = @import("../term/grid.zig");
const State = @import("../term/state.zig").TerminalState;
const Page = @import("snapshot_page.zig").Page;

// Snapshot history may retain pages from before the last resize.
pub const Writer = struct {
    state: *State,
    rows: usize = 0,
    col: usize = 0,
    open: bool = false,

    fn start(self: *Writer) void {
        if (self.open and self.col < self.state.ring.cols) return;
        if (self.rows >= self.state.ring.screen_rows) _ = self.state.ring.advanceScreen();
        self.rows += 1;
        self.col = 0;
        self.open = true;
    }

    fn row(self: *Writer) usize {
        return @min(self.rows, self.state.ring.screen_rows) - 1;
    }

    pub fn append(self: *Writer, page: Page) void {
        for (page.wrapped, 0..) |wrapped, index| {
            const cells = page.cells[index * page.cols ..][0..page.cols];
            var count = cells.len;
            if (!wrapped) while (count > 0 and grid.isDefaultCell(cells[count - 1])) {
                count -= 1;
            };
            if (count == 0) self.start();
            for (cells[0..count], 0..) |cell, i| {
                self.start();
                // Keep a wide character and its spacer on the same row.
                if (self.state.ring.cols > 1 and self.col == self.state.ring.cols - 1 and cell.char != 0 and i + 1 < count and cells[i + 1].char == 0) {
                    self.state.ring.setScreenWrapped(self.row(), true);
                    self.col += 1;
                    self.start();
                }
                self.state.ring.getScreenRowMut(self.row())[self.col] = cell;
                self.col += 1;
                self.state.ring.setScreenWrapped(self.row(), self.col == self.state.ring.cols);
            }
            if (!wrapped) {
                self.state.ring.setScreenWrapped(self.row(), false);
                self.open = false;
            }
        }
    }
};

test "history rows reflow across page boundaries without losing hard line breaks" {
    const std = @import("std");
    var state = try State.init(std.testing.allocator, 3, 3, 10);
    defer state.deinit();
    var first = [_]grid.Cell{ .{ .char = 'a' }, .{ .char = 'b' } };
    var second = [_]grid.Cell{ .{ .char = 'c' }, .{ .char = 'd' }, .{}, .{} };
    var first_wrap = [_]bool{true};
    var second_wrap = [_]bool{ false, false };
    var writer = Writer{ .state = &state };
    writer.append(.{ .cols = 2, .cells = &first, .wrapped = &first_wrap, .allocator = std.testing.allocator });
    writer.append(.{ .cols = 2, .cells = &second, .wrapped = &second_wrap, .allocator = std.testing.allocator });
    try std.testing.expectEqual(@as(usize, 3), writer.rows);
    try std.testing.expectEqual(@as(u21, 'c'), state.ring.getScreenCell(0, 2).char);
    try std.testing.expectEqual(@as(u21, 'd'), state.ring.getScreenCell(1, 0).char);
    try std.testing.expect(state.ring.getScreenWrapped(0));
    try std.testing.expect(!state.ring.getScreenWrapped(1));
}
