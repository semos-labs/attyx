const std = @import("std");
const rpc = @import("client.zig");
const codec = struct {
    const max_tabs = 16;
    const max_title_len = 128;
    const title_flag_explicit = 1;
    const SplitDirection = enum { vertical, horizontal };
    const Node = struct { tag: enum { leaf, branch }, pane_id: u32 = 0, direction: SplitDirection = .vertical, ratio_x100: u16 = 50, ratio: f32 = 0.5, child_left: u8 = 0, child_right: u8 = 0 };
    const TabLayout = struct { node_count: u8 = 0, root_idx: u8 = 0, focused_idx: u8 = 0, title_len: u8 = 0, title_flags: u8 = 0, title: [128]u8 = undefined, nodes: [15]Node = undefined };
    const LayoutInfo = struct { tab_count: u8 = 0, active_tab: u8 = 0, focused_pane_id: u32 = 0, tabs: [16]TabLayout = .{TabLayout{}} ** 16 };
};

pub const Block = struct {
    id: [64]u8 = undefined,
    len: u8 = 0,
    pub fn init(value: []const u8) !Block {
        if (value.len == 0 or value.len > 64) return error.InvalidRexMessage;
        var result = Block{ .len = @intCast(value.len) };
        @memcpy(result.id[0..value.len], value);
        return result;
    }
    pub fn name(self: *const Block) []const u8 {
        return self.id[0..self.len];
    }
};

pub const View = struct {
    revision: i64 = 0,
    layout: codec.LayoutInfo = .{},
    windows: [16]Block = undefined,
    layers: [16]Block = undefined,
    floating: [16]bool = .{false} ** 16,
    zoomed: [16]bool = .{false} ** 16,
    blocks: [32]Block = undefined,
    count: u8 = 0,

    fn blockId(self: *View, value: []const u8) !u32 {
        if (value.len == 0 or value.len > 64) return error.InvalidRexMessage;
        for (self.blocks[0..self.count]) |*b| if (std.mem.eql(u8, b.name(), value)) return error.DuplicateRexBlock;
        if (self.count == self.blocks.len) return error.RexLayoutTooLarge;
        const block = &self.blocks[self.count];
        block.len = @intCast(value.len);
        @memcpy(block.id[0..value.len], value);
        self.count += 1;
        return self.count;
    }

    fn node(self: *View, tab: *codec.TabLayout, value: std.json.Value, focused: []const u8) anyerror!u8 {
        if (tab.node_count == tab.nodes.len) return error.RexLayoutTooLarge;
        const index = tab.node_count;
        tab.node_count += 1;
        if (value != .object) return error.InvalidRexMessage;
        if (value.object.get("block_id")) |bid| {
            if (bid == .string) {
                const id = try self.blockId(bid.string);
                tab.nodes[index] = .{ .tag = .leaf, .pane_id = id };
                if (tab.focused_idx == 0) tab.focused_idx = index;
                if (std.mem.eql(u8, bid.string, focused)) tab.focused_idx = index;
                return index;
            }
        }
        const split = try rpc.field(value, "split");
        const direction = try rpc.string(split, "direction");
        const ratio_value = try rpc.field(split, "ratio");
        const ratio: f64 = switch (ratio_value) {
            .float => ratio_value.float,
            .integer => @floatFromInt(ratio_value.integer),
            else => return error.InvalidRexMessage,
        };
        if (!std.math.isFinite(ratio) or ratio <= 0 or ratio >= 1) return error.InvalidRexMessage;
        const before = try self.node(tab, try rpc.field(split, "before"), focused);
        const after = try self.node(tab, try rpc.field(split, "after"), focused);
        tab.nodes[index] = .{ .tag = .branch, .direction = if (std.mem.eql(u8, direction, "horizontal")) .vertical else if (std.mem.eql(u8, direction, "vertical")) .horizontal else return error.InvalidRexMessage, .ratio_x100 = @intFromFloat(@max(1, @min(99, @round(ratio * 100)))), .ratio = @floatCast(ratio), .child_left = before, .child_right = after };
        return index;
    }
};

pub fn decode(value: std.json.Value) !View {
    var result = View{};
    result.revision = rpc.integer(value, "revision") catch 0;
    const windows = try rpc.field(value, "windows");
    if (windows == .null) return result;
    if (windows != .array or windows.array.items.len > codec.max_tabs) return error.RexLayoutTooLarge;
    const active = rpc.string(value, "active_window_id") catch "";
    for (windows.array.items) |window| {
        const layers = try rpc.field(window, "layers");
        if (layers == .null) continue;
        if (layers != .array) return error.InvalidRexMessage;
        for (layers.array.items) |layer| {
            const tree = try rpc.field(layer, "layout");
            if (tree == .null) continue;
            if (result.layout.tab_count == codec.max_tabs) return error.RexLayoutTooLarge;
            const ti = result.layout.tab_count;
            const tab = &result.layout.tabs[ti];
            result.windows[ti] = try Block.init(try rpc.string(window, "window_id"));
            result.layers[ti] = try Block.init(rpc.string(layer, "layer_id") catch "tiled");
            result.floating[ti] = !std.mem.eql(u8, try rpc.string(layer, "kind"), "tiled");
            const label = rpc.string(window, "label") catch "Rex";
            tab.title_len = @intCast(@min(label.len, codec.max_title_len));
            @memcpy(tab.title[0..tab.title_len], label[0..tab.title_len]);
            if (result.floating[ti]) {
                const suffix = " (floating)";
                tab.title_len = @intCast(@min(tab.title_len, tab.title.len - suffix.len));
                @memcpy(tab.title[tab.title_len..][0..suffix.len], suffix);
                tab.title_len += suffix.len;
            }
            tab.title_flags = codec.title_flag_explicit;
            const focused = rpc.string(window, "focused_block_id") catch "";
            const first_block = result.count;
            tab.root_idx = try result.node(tab, tree, focused);
            var owns_focus = false;
            for (result.blocks[first_block..result.count]) |block| if (std.mem.eql(u8, block.name(), focused)) {
                owns_focus = true;
                break;
            };
            const zoomed = rpc.string(window, "zoomed_block_id") catch "";
            result.zoomed[ti] = owns_focus and std.mem.eql(u8, zoomed, focused);
            if (std.mem.eql(u8, result.windows[ti].name(), active) and (owns_focus or !result.floating[ti])) {
                result.layout.active_tab = ti;
                result.layout.focused_pane_id = tab.nodes[tab.focused_idx].pane_id;
            }
            result.layout.tab_count += 1;
        }
    }
    return result;
}

test "Rex view preserves split direction, ratio, tab title and focus" {
    const source =
        \\{"active_window_id":"w1","windows":[{"window_id":"w1","label":"build","focused_block_id":"b2","layers":[{"kind":"tiled","layout":{"split":{"direction":"horizontal","ratio":0.3,"before":{"block_id":"b1"},"after":{"block_id":"b2"}}}}]}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, source, .{});
    defer parsed.deinit();
    const view = try decode(parsed.value);
    try std.testing.expectEqual(@as(u8, 2), view.count);
    try std.testing.expectEqualStrings("b2", view.blocks[1].name());
    try std.testing.expectEqual(@as(u32, 2), view.layout.focused_pane_id);
    try std.testing.expectEqual(codec.SplitDirection.vertical, view.layout.tabs[0].nodes[0].direction);
    try std.testing.expectEqual(@as(u16, 30), view.layout.tabs[0].nodes[0].ratio_x100);
}

test "Rex floating layers remain accessible as tabs with remote focus and zoom" {
    const source =
        \\{"active_window_id":"w1","windows":[{"window_id":"w1","label":"work","focused_block_id":"b2","zoomed_block_id":"b2","layers":[{"layer_id":"l1","kind":"tiled","layout":{"block_id":"b1"}},{"layer_id":"l2","kind":"floating","layout":{"block_id":"b2"}}]}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, source, .{});
    defer parsed.deinit();
    const view = try decode(parsed.value);
    try std.testing.expectEqual(@as(u8, 2), view.layout.tab_count);
    try std.testing.expectEqual(@as(u8, 1), view.layout.active_tab);
    try std.testing.expect(view.floating[1] and view.zoomed[1]);
    try std.testing.expectEqualStrings("l2", view.layers[1].name());
    try std.testing.expectEqualStrings("work (floating)", view.layout.tabs[1].title[0..view.layout.tabs[1].title_len]);
}
