const std = @import("std");
const attyx = @import("attyx");
const rex = @import("rex_ui.zig");
const terminal = @import("../terminal.zig");
const input = @import("input.zig");
const codec = @import("../layout_codec.zig");
const TabManager = @import("../tab_manager.zig").TabManager;
const SessionClient = @import("../session_client.zig").SessionClient;

test "Rex drag end saves the nested border through the shared host" {
    const a = std.testing.allocator;
    var info = codec.LayoutInfo{ .tab_count = 1 };
    info.tabs[0] = .{ .node_count = 5, .root_idx = 0, .focused_idx = 1 };
    info.tabs[0].nodes[0] = .{ .tag = .branch, .direction = .vertical, .child_left = 1, .child_right = 2 };
    info.tabs[0].nodes[1] = .{ .tag = .leaf, .pane_id = 1 };
    info.tabs[0].nodes[2] = .{ .tag = .branch, .direction = .horizontal, .child_left = 3, .child_right = 4 };
    info.tabs[0].nodes[3] = .{ .tag = .leaf, .pane_id = 2 };
    info.tabs[0].nodes[4] = .{ .tag = .leaf, .pane_id = 3 };
    var mgr = TabManager{ .allocator = a };
    try mgr.reconstructFromLayout(&info, 40, 120, 10);
    defer mgr.deinit();
    const layout = mgr.activeLayout();
    layout.pool[0].ratio = 0.6723;
    layout.pool[2].ratio = 0.3712;
    layout.layout(40, 120);
    const outer = rex.splitResize(layout, 0).?;
    try std.testing.expectEqual(@as(u32, 1), outer.before);
    try std.testing.expectEqual(@as(u32, 2), outer.after);
    try std.testing.expectEqual(.horizontal, outer.direction);
    try std.testing.expectEqual(@as(f32, 0.6723), outer.ratio);
    try std.testing.expect(rex.splitResize(layout, 1) == null);
    try std.testing.expect(rex.splitResize(layout, 255) == null);

    const host = try a.create(attyx.rex_host.Host);
    host.* = .{ .allocator = a, .socket = try a.dupe(u8, "/unused") };
    defer host.deinit();
    var sc = SessionClient{ .allocator = a, .rex_host = host, .rex_epoch = 7 };
    var state = rex.State{ .host = host, .active = true, .selected = 1, .displayed = 1 };
    var ctx: terminal.PtyThreadCtx = undefined;
    ctx.tab_mgr = &mgr;
    ctx.session_client = &sc;
    ctx.rex = &state;
    ctx.grid_rows = 40;
    ctx.grid_cols = 120;
    input.g_split_drag_branch = 2;
    input.g_split_drag_end_pending = 1;
    defer {
        input.g_split_drag_branch = 255;
        input.g_split_drag_end_pending = 0;
        terminal.g_split_drag_active = 0;
    }
    @import("actions.zig").processSplitDrag(&ctx);
    try std.testing.expectEqual(@as(usize, 4), host.commands.items.len);
    const resize = host.commands.items[0].split_resize;
    try std.testing.expectEqual(@as(u64, 7), resize.epoch);
    try std.testing.expectEqual(@as(u32, 2), resize.change.before);
    try std.testing.expectEqual(@as(u32, 3), resize.change.after);
    try std.testing.expectEqual(.vertical, resize.change.direction);
    try std.testing.expectEqual(@as(f32, 0.3712), resize.change.ratio);
    try std.testing.expectEqual(@as(u8, 255), input.g_split_drag_branch);
    try std.testing.expect(!rex.handleAction(&ctx, .pane_resize_left));
    state.selected = 2;
    try std.testing.expect(rex.handleAction(&ctx, .pane_resize_left));
    rex.resizeSplit(&ctx, 0);
    try std.testing.expectEqual(@as(usize, 4), host.commands.items.len);
}
