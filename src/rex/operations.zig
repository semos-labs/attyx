const rpc = @import("client.zig");
const model = @import("layout.zig");

pub const Operation = enum { new_tab, close_tab, split_vertical, split_horizontal, close_pane, focus_pane, zoom, move_left, move_right, rename_tab, rotate, upload, popup, new_tab_wait, split_vertical_wait, split_horizontal_wait };

pub fn perform(client: *rpc.Client, session: []const u8, view: *const model.View, pane: u32, tab: u8, operation: Operation, text: []const u8) !?model.Block {
    if (pane == 0 or pane > view.count or tab >= view.layout.tab_count) return error.InvalidRexPane;
    const block = view.blocks[pane - 1].name();
    const waiting = isWait(operation);
    const Options = struct { login: bool = false, shell: []const u8, command: []const []const u8, exit: struct { on_completion: bool } };
    if (operation == .popup and (text.len < 4 or text[0] < 1 or text[0] > 100 or text[1] < 1 or text[1] > 100)) return error.InvalidRexPopup;
    const argv = [_][]const u8{ "/bin/sh", "-c", if (operation == .popup) text[3..] else text };
    const shell = .{ .block = .{ .flavor = "com.superlogical.terminal.shell", .options = if (waiting or operation == .popup) Options{ .shell = "none", .command = &argv, .exit = .{ .on_completion = !waiting } } else @as(?Options, null) } };
    if (operation == .focus_pane) {
        var owned = try client.call("session.own_block", .{ .session_id = session, .block_ids = .{block}, .mode = "take" });
        owned.deinit();
    }
    if (operation == .rotate) {
        const nodes = view.layout.tabs[tab].nodes[0..view.layout.tabs[tab].node_count];
        var previous: ?u32 = null;
        // Adjacent swaps from right to left match Attyx's clockwise rotation.
        var i = nodes.len;
        while (i > 0) {
            i -= 1;
            if (nodes[i].tag != .leaf) continue;
            if (previous) |other| {
                var swapped = try client.call("session.swap_blocks", .{ .session_id = session, .block_id = view.blocks[nodes[i].pane_id - 1].name(), .other_block_id = view.blocks[other - 1].name() });
                swapped.deinit();
            } else previous = nodes[i].pane_id;
        }
        return null;
    }
    var reply = switch (operation) {
        .rotate, .upload => unreachable,
        .popup => blk: {
            const w = @as(f32, @floatFromInt(text[0])) / 100;
            const h = @as(f32, @floatFromInt(text[1])) / 100;
            break :blk try client.call("session.new_layer", .{ .session_id = session, .window_id = view.windows[tab].name(), .layout = shell, .bounds = [4]f32{ (1 - w) / 2, (1 - h) / 2, w, h }, .focus = true });
        },
        .rename_tab => try client.call("session.set_window_label", .{ .session_id = session, .window_id = view.windows[tab].name(), .label = text }),
        .new_tab, .new_tab_wait => try client.call("session.new_window", .{ .session_id = session, .layout = shell, .focus = true }),
        .close_tab => if (view.floating[tab]) try client.call("session.close_layer", .{ .session_id = session, .layer_id = view.layers[tab].name() }) else try client.call("session.close_window", .{ .session_id = session, .window_id = view.windows[tab].name() }),
        .close_pane => try client.call("block.close", .{ .session_id = session, .block_id = block }),
        .zoom => try client.call("session.zoom_block", .{ .session_id = session, .block_id = block }),
        .move_left, .move_right => blk: {
            if (view.floating[tab]) return error.UnsupportedRexOperation;
            const before = moveBefore(view, tab, operation == .move_right);
            break :blk try client.call("session.move_window", .{ .session_id = session, .window_id = view.windows[tab].name(), .before_window_id = before });
        },
        .focus_pane => try client.call("session.focus_block", .{ .session_id = session, .block_id = block }),
        .split_vertical, .split_horizontal, .split_vertical_wait, .split_horizontal_wait => try client.call("session.new_split", .{
            .session_id = session,
            .anchor_id = block,
            .direction = if (operation == .split_vertical or operation == .split_vertical_wait) @as([]const u8, "horizontal") else "vertical",
            .side = "after",
            .layout = shell,
            .focus = true,
        }),
    };
    defer reply.deinit();
    if (waiting or operation == .popup or operation == .new_tab or operation == .split_vertical or operation == .split_horizontal) {
        const ids = try rpc.field(try rpc.field(reply.value, "payload"), "block_ids");
        if (ids != .array or ids.array.items.len != 1 or ids.array.items[0] != .string) return error.InvalidRexMessage;
        return try model.Block.init(ids.array.items[0].string);
    }
    return null;
}

fn moveBefore(view: *const model.View, tab: u8, right: bool) ?[]const u8 {
    const std = @import("std");
    var windows: [16]u8 = undefined;
    var count: usize = 0;
    var current: usize = 0;
    for (0..view.layout.tab_count) |i| {
        if (i > 0 and std.mem.eql(u8, view.windows[i].name(), view.windows[i - 1].name())) continue;
        if (std.mem.eql(u8, view.windows[i].name(), view.windows[tab].name())) current = count;
        windows[count] = @intCast(i);
        count += 1;
    }
    if (count <= 1) return null;
    const before: usize = if (right)
        (if (current == count - 1) 0 else current + 2)
    else
        (if (current == 0) count else current - 1);
    return if (before < count) view.windows[windows[before]].name() else null;
}

test "rex tab ordering skips floating layers and wraps at both ends" {
    const std = @import("std");
    var view = model.View{};
    view.layout.tab_count = 4;
    view.windows[0] = try model.Block.init("a");
    view.windows[1] = try model.Block.init("a");
    view.windows[2] = try model.Block.init("b");
    view.windows[3] = try model.Block.init("c");
    try std.testing.expectEqualStrings("c", moveBefore(&view, 0, true).?);
    try std.testing.expectEqualStrings("a", moveBefore(&view, 2, false).?);
    try std.testing.expect(moveBefore(&view, 0, false) == null);
    try std.testing.expectEqualStrings("a", moveBefore(&view, 3, true).?);
}

pub fn isWait(operation: Operation) bool {
    return operation == .new_tab_wait or operation == .split_vertical_wait or operation == .split_horizontal_wait;
}
