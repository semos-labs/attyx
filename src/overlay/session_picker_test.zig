const std = @import("std");
const picker = @import("session_picker.zig");
const SessionPickerState = picker.SessionPickerState;
const PickerMode = picker.PickerMode;

test "applyFilter: empty filter returns all" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 5, .alive = true };
    @memcpy(state.entries[0].name[0..5], "alpha");
    state.entries[1] = .{ .id = 2, .name_len = 4, .alive = true };
    @memcpy(state.entries[1].name[0..4], "beta");
    state.entry_count = 2;
    state.applyFilter();
    try std.testing.expectEqual(@as(u8, 2), state.filtered_count);
}

test "applyFilter: filter narrows results" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 5, .alive = true };
    @memcpy(state.entries[0].name[0..5], "alpha");
    state.entries[1] = .{ .id = 2, .name_len = 4, .alive = true };
    @memcpy(state.entries[1].name[0..4], "beta");
    state.entry_count = 2;
    state.filter_buf[0] = 'a';
    state.filter_buf[1] = 'l';
    state.filter_len = 2;
    state.applyFilter();
    try std.testing.expectEqual(@as(u8, 1), state.filtered_count);
    try std.testing.expectEqual(@as(u8, 0), state.filtered_indices[0]);
}

test "handleChar: filter input in browsing mode" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 5, .alive = true };
    @memcpy(state.entries[0].name[0..5], "alpha");
    state.entry_count = 1;
    state.applyFilter();
    const action = state.handleChar('x');
    try std.testing.expectEqual(@as(u8, 1), state.filter_len);
    switch (action) {
        .none => {},
        else => return error.TestUnexpectedResult,
    }
}

test "handleCmd: navigation up/down wraps" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "one");
    state.entries[1] = .{ .id = 2, .name_len = 3, .alive = true };
    @memcpy(state.entries[1].name[0..3], "two");
    state.entry_count = 2;
    state.applyFilter();
    // Two sessions, New session, and New Rex session.
    _ = state.handleCmd(10); // down
    try std.testing.expectEqual(@as(u8, 1), state.selected);
    _ = state.handleCmd(10); // down
    try std.testing.expectEqual(@as(u8, 2), state.selected); // "New session"
    _ = state.handleCmd(10); // New Rex
    try std.testing.expectEqual(@as(u8, 3), state.selected);
    _ = state.handleCmd(10); // down wraps
    try std.testing.expectEqual(@as(u8, 0), state.selected);
    _ = state.handleCmd(9); // up wraps
    try std.testing.expectEqual(@as(u8, 3), state.selected);
}

test "handleCmd: enter on session returns switch_session" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 42, .name_len = 4, .alive = true };
    @memcpy(state.entries[0].name[0..4], "test");
    state.entry_count = 1;
    state.applyFilter();
    state.selected = 0;
    const action = state.handleCmd(8); // Enter
    switch (action) {
        .switch_session => |id| try std.testing.expectEqual(@as(u32, 42), id),
        else => return error.TestUnexpectedResult,
    }
}

test "move mode: enter returns move_to_session and hides New entry" {
    var state = SessionPickerState{};
    state.move_mode = true;
    state.entries[0] = .{ .id = 11, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "one");
    state.entries[1] = .{ .id = 22, .name_len = 3, .alive = true };
    @memcpy(state.entries[1].name[0..3], "two");
    state.entry_count = 2;
    state.applyFilter();

    // No "New session" row in move mode.
    try std.testing.expectEqual(@as(u8, 2), state.totalCount());

    state.selected = 1;
    const action = state.handleCmd(8); // Enter
    switch (action) {
        .move_to_session => |id| try std.testing.expectEqual(@as(u32, 22), id),
        else => return error.TestUnexpectedResult,
    }

    // Rename/kill/detach shortcuts are disabled while picking a move target.
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
    _ = state.handleCmd(11); // Ctrl-R
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
    _ = state.handleCmd(12); // Ctrl-X
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
}

test "handleCmd: enter on 'New session' returns create_session" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "one");
    state.entry_count = 1;
    state.applyFilter();
    state.selected = 1; // "New session" entry
    const action = state.handleCmd(8); // Enter
    switch (action) {
        .create_session => {},
        else => return error.TestUnexpectedResult,
    }
}

test "createRowVisible: shown for new valid name, hidden for exact match" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "one");
    state.entry_count = 1;

    // No filter → no create row.
    state.applyFilter();
    try std.testing.expect(!state.createRowVisible());

    // Typed a fresh, valid name → create row visible.
    @memcpy(state.filter_buf[0..3], "two");
    state.filter_len = 3;
    state.applyFilter();
    try std.testing.expect(state.createRowVisible());

    // Typed an exact existing session name → suppressed.
    @memcpy(state.filter_buf[0..3], "one");
    state.filter_len = 3;
    state.applyFilter();
    try std.testing.expect(!state.createRowVisible());

    // Invalid name → suppressed.
    @memcpy(state.filter_buf[0..3], "a/b");
    state.filter_len = 3;
    state.applyFilter();
    try std.testing.expect(!state.createRowVisible());
}

test "handleCmd: enter on 'Create' row returns create_session_named" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 1, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "one");
    state.entry_count = 1;
    @memcpy(state.filter_buf[0..3], "two"); // doesn't match "one"
    state.filter_len = 3;
    state.applyFilter();

    // Rows: [create "two"], [New session]. Create is first.
    try std.testing.expectEqual(@as(u8, 0), state.filtered_count);
    state.selected = 0;
    switch (state.handleCmd(8)) {
        .create_session_named => |name| try std.testing.expectEqualStrings("two", name),
        else => return error.TestUnexpectedResult,
    }

    // Last row is still plain "New session".
    state.selected = 1;
    switch (state.handleCmd(8)) {
        .create_session => {},
        else => return error.TestUnexpectedResult,
    }
}

test "handleCmd: rename flow" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 5, .name_len = 3, .alive = true };
    @memcpy(state.entries[0].name[0..3], "old");
    state.entry_count = 1;
    state.applyFilter();
    state.selected = 0;

    // Ctrl-R enters rename mode
    _ = state.handleCmd(11);
    try std.testing.expectEqual(PickerMode.renaming, state.mode);
    try std.testing.expectEqual(@as(u8, 3), state.rename_len);

    // Type new name
    _ = state.handleChar('X');
    try std.testing.expectEqual(@as(u8, 4), state.rename_len);

    // Backspace
    _ = state.handleCmd(1);
    try std.testing.expectEqual(@as(u8, 3), state.rename_len);

    // Enter commits
    const action = state.handleCmd(8);
    switch (action) {
        .rename_session => |rs| {
            try std.testing.expectEqual(@as(u32, 5), rs.id);
            try std.testing.expectEqualStrings("old", rs.name);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
}

test "handleCmd: kill confirmation flow" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 7, .name_len = 4, .alive = true };
    @memcpy(state.entries[0].name[0..4], "kill");
    state.entry_count = 1;
    state.applyFilter();
    state.selected = 0;

    // Ctrl-X enters confirm mode
    _ = state.handleCmd(12);
    try std.testing.expectEqual(PickerMode.confirm_kill, state.mode);

    // 'y' confirms
    const action = state.handleChar('y');
    switch (action) {
        .kill_session => |id| try std.testing.expectEqual(@as(u32, 7), id),
        else => return error.TestUnexpectedResult,
    }
}

test "adjustScroll: viewport clamping" {
    var state = SessionPickerState{};
    state.visible_rows = 3;
    state.entries[0] = .{ .id = 1, .name_len = 1, .alive = true };
    state.entries[0].name[0] = 'a';
    state.entries[1] = .{ .id = 2, .name_len = 1, .alive = true };
    state.entries[1].name[0] = 'b';
    state.entries[2] = .{ .id = 3, .name_len = 1, .alive = true };
    state.entries[2].name[0] = 'c';
    state.entries[3] = .{ .id = 4, .name_len = 1, .alive = true };
    state.entries[3].name[0] = 'd';
    state.entry_count = 4;
    state.applyFilter();

    // total = 5 (4 sessions + New), visible_rows = 3
    state.selected = 4; // last item
    state.adjustScroll();
    try std.testing.expectEqual(@as(u8, 2), state.scroll_offset);

    state.selected = 0;
    state.adjustScroll();
    try std.testing.expectEqual(@as(u8, 0), state.scroll_offset);
}

test "rex picker distinguishes local and remote IDs and retains default-named remote sessions" {
    var state = SessionPickerState{};
    state.entries[0] = .{ .id = 7, .alive = true, .name_len = 5 };
    @memcpy(state.entries[0].name[0..5], "local");
    state.entries[1] = .{ .rex = true, .id = 7, .alive = true, .name_len = 7, .rex_id_len = 9 };
    @memcpy(state.entries[1].name[0..7], "default");
    @memcpy(state.entries[1].rex_id[0..9], "session:x");
    state.entry_count = 2;
    state.applyFilter();
    try std.testing.expectEqual(@as(u8, 2), state.filtered_count);
    state.selected = 0;
    try std.testing.expectEqual(@as(u32, 7), state.handleCmd(8).switch_session);
    state.selected = 1;
    try std.testing.expectEqualStrings("session:x", state.handleCmd(8).switch_rex.id);
    _ = state.handleCmd(11);
    try std.testing.expectEqual(PickerMode.renaming, state.mode);
    _ = state.handleCmd(13);
    for ("renamed") |b| _ = state.handleChar(b);
    const renamed = state.handleCmd(8).rex_action;
    try std.testing.expectEqualStrings("session:x", renamed.id);
    try std.testing.expectEqualStrings("renamed", renamed.label);
    _ = state.handleCmd(12);
    try std.testing.expectEqual(PickerMode.confirm_kill, state.mode);
    const deleted = state.handleChar('y').rex_action;
    try std.testing.expect(deleted.op == .delete);
    try std.testing.expectEqualStrings("session:x", deleted.id);
}

test "Rex creation and transfer use remote picker actions" {
    var state = SessionPickerState{};
    picker.create.name(&state, 3);
    try std.testing.expect(state.creating_rex);
    for ("build") |b| _ = state.handleChar(b);
    const created = state.handleCmd(8).rex_action;
    try std.testing.expect(created.op == .create);
    try std.testing.expectEqual(@as(u8, 3), created.server);
    try std.testing.expectEqualStrings("build", created.label);
    state.entries[0] = .{ .rex = true, .alive = true, .rex_id_len = 9 };
    @memcpy(state.entries[0].rex_id[0..9], "session:x");
    state.entry_count = 1;
    state.move_mode = true;
    state.applyFilter();
    state.selected = 0;
    try std.testing.expect(state.handleCmd(8).rex_action.op == .move);
}

test "rex connection form edits, cancels and submits a bounded endpoint" {
    var state = SessionPickerState{};
    state.selected = state.totalCount() - 1;
    _ = state.handleCmd(8);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
    _ = state.handleCmd(8);
    try std.testing.expectEqual(PickerMode.connecting, state.mode);
    try std.testing.expect(state.handleCmd(8) == .none);
    for ("ssh://build/run/rex.sockx") |b| _ = state.handleChar(b);
    _ = state.handleCmd(1);
    try std.testing.expectEqualStrings("ssh://build/run/rex.sock", state.handleCmd(8).connect_rex);
    _ = state.handleCmd(13);
    try std.testing.expectEqual(@as(u16, 0), state.connection_len);
    for (0..300) |_| _ = state.handleChar('a');
    try std.testing.expectEqual(@as(u16, 256), state.connection_len);
    _ = state.handleCmd(7);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
    _ = state.handleCmd(7);
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
}

test "rex panel uses add actions, a trailing dinosaur icon and the shared active marker" {
    const panel = @import("session_picker_panel.zig");
    for ([_]bool{ false, true }) |remote_active| {
        var state = SessionPickerState{};
        var entries = [_]picker.SessionEntry{
            .{ .rex = true, .rex_active = remote_active, .id = 7, .alive = true, .name_len = 5, .ready = 2 },
            .{ .id = 7, .alive = true, .name_len = 5 },
        };
        @memcpy(entries[0].name[0..5], "build");
        @memcpy(entries[1].name[0..5], "local");
        state.load(&entries, 2, if (remote_active) null else 7);
        const result = try panel.renderSessionPicker(std.testing.allocator, &state, 120, 40, .{ .active = "●", .agent = "A" }, .{});
        defer std.testing.allocator.free(result.cells);
        var text: [2400]u8 = undefined;
        try std.testing.expect(result.cells.len <= text.len);
        for (result.cells, 0..) |cell, i| text[i] = std.math.cast(u8, cell.char) orelse ' ';
        const rendered = text[0..result.cells.len];
        const remote = std.mem.indexOf(u8, rendered, "build").?;
        const local = std.mem.indexOf(u8, rendered, "local").?;
        const remote_row = remote / result.width;
        var server: ?usize = null;
        var dots: usize = 0;
        for (result.cells, 0..) |cell, i| {
            if (cell.char == @import("../render/rex_icon.zig").codepoint) {
                try std.testing.expect(server == null);
                server = i;
                try std.testing.expectEqual(@as(u8, 255), cell.fg.r);
                try std.testing.expectEqual(@as(u8, 255), cell.fg.g);
                try std.testing.expectEqual(@as(u8, 255), cell.fg.b);
            }
            if (cell.char == '●') {
                dots += 1;
                try std.testing.expectEqual(if (remote_active) remote - 2 else local - 2, i);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), dots);
        try std.testing.expect(server != null);
        try std.testing.expect(server.? > remote + "build".len);
        try std.testing.expectEqual(remote_row, server.? / result.width);
        try std.testing.expectEqualStrings(" A 2/0/0", rendered[server.? + 1 ..][0..8]);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "[R]") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "+ New Rex session...") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "+ New Rex session...") != null);
    }
}

test "rex picker fits full local and remote lists and prioritizes the active remote" {
    var entries: [64]picker.SessionEntry = undefined;
    for (&entries, 0..) |*entry, i| {
        entry.* = .{ .id = @intCast(i), .alive = true, .rex = i >= 32, .name_len = 1, .rex_active = i == 63 };
        entry.name[0] = 'x';
    }
    var state = SessionPickerState{};
    state.load(&entries, 64, null);
    try std.testing.expectEqual(@as(u8, 64), state.filtered_count);
    try std.testing.expect(state.entries[0].rex_active);
    state.selected = 63;
    _ = state.handleCmd(10);
    try std.testing.expectEqual(@as(u8, 64), state.selected);
    try std.testing.expect(state.handleCmd(8) == .create_session);
}

test "rex connection panel hides session actions and restores them on cancel" {
    const panel = @import("session_picker_panel.zig");
    var state = SessionPickerState{ .mode = .connecting, .scroll_offset = 5 };
    var text: [2400]u8 = undefined;
    for ([_]PickerMode{ .connecting, .browsing }) |mode| {
        state.mode = mode;
        const result = try panel.renderSessionPicker(std.testing.allocator, &state, 120, 40, .{}, .{});
        defer std.testing.allocator.free(result.cells);
        for (result.cells, 0..) |cell, i| text[i] = std.math.cast(u8, cell.char) orelse ' ';
        const rendered = text[0..result.cells.len];
        if (mode == .connecting) {
            try std.testing.expect(std.mem.indexOf(u8, rendered, "New Rex session") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "Rex server:") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "enter continue") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "New session") == null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "[R]") == null);
            _ = state.handleCmd(7);
            state.scroll_offset = 0;
        } else {
            try std.testing.expect(std.mem.indexOf(u8, rendered, "New session") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "+ New Rex session") != null);
        }
    }
}

test "new Rex flow selects an explicit server and backs out without creating" {
    var state = SessionPickerState{ .server_count = 2, .visible_rows = 1 };
    state.servers[0] = .{ .index = 1 };
    state.servers[1] = .{ .index = 6 };
    // Local creation remains immediate.
    try std.testing.expect(state.handleCmd(8) == .create_session);
    state.selected = state.totalCount() - 1;
    try std.testing.expect(state.handleCmd(8) == .none);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
    try std.testing.expectEqual(@as(u8, 3), state.totalCount());
    _ = state.handleChar('x');
    try std.testing.expectEqual(@as(u8, 0), state.filter_len);
    _ = state.handleCmd(10);
    try std.testing.expectEqual(@as(u8, 1), state.scroll_offset);
    try std.testing.expectEqual(@as(u8, 6), state.handleCmd(8).create_rex_on);
    // Successful connection resumes on the name step for that exact server.
    picker.create.name(&state, 6);
    try std.testing.expect(state.handleCmd(8) == .none);
    for ("work") |ch| _ = state.handleChar(ch);
    _ = state.handleCmd(7);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
    try std.testing.expect(!state.creating_rex);
    _ = state.handleCmd(9); // Wrap to New server.
    _ = state.handleCmd(8);
    try std.testing.expectEqual(PickerMode.connecting, state.mode);
    _ = state.handleCmd(7);
    _ = state.handleCmd(7);
    try std.testing.expectEqual(PickerMode.browsing, state.mode);
    try std.testing.expectEqual(state.totalCount() - 1, state.selected);
}

test "Rex creation panel shows servers including empty hosts and no main picker actions" {
    const panel = @import("session_picker_panel.zig");
    var state = SessionPickerState{ .server_count = 2, .visible_rows = 3 };
    const hosts = [_][]const u8{ "ssh://build/tmp/rex.sock", "ssh://empty/tmp/rex.sock" };
    for (hosts, 0..) |host, i| {
        state.servers[i] = .{ .index = @intCast(i + 2), .label_len = @intCast(host.len) };
        @memcpy(state.servers[i].label[0..host.len], host);
    }
    picker.create.choose(&state);
    const result = try panel.renderSessionPicker(std.testing.allocator, &state, 120, 40, .{}, .{});
    defer std.testing.allocator.free(result.cells);
    var text: [2400]u8 = undefined;
    for (result.cells, 0..) |cell, i| text[i] = std.math.cast(u8, cell.char) orelse ' ';
    const rendered = text[0..result.cells.len];
    for (hosts) |host| try std.testing.expect(std.mem.indexOf(u8, rendered, host) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "+ Connect new server...") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "+ New session") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "+ New Rex session") == null);
    try std.testing.expect(result.cursor_col == null);
}

test "Ctrl-R renames the chosen Rex server with the existing rename editor" {
    var state = SessionPickerState{ .server_count = 2 };
    state.servers[0] = .{ .index = 1, .label_len = 12 };
    @memcpy(state.servers[0].label[0..12], "ssh://one/sx");
    state.servers[1] = .{ .index = 6, .name_len = 5 };
    @memcpy(state.servers[1].name[0..5], "Build");
    picker.create.choose(&state);
    state.selected = 1;
    _ = state.handleCmd(11);
    try std.testing.expectEqual(PickerMode.renaming, state.mode);
    try std.testing.expectEqualStrings("Build", state.rename_buf[0..state.rename_len]);
    try std.testing.expectEqual(@as(?u8, 6), state.renaming_server);
    _ = state.handleCmd(13);
    try std.testing.expect(state.handleCmd(8) == .none);
    for ("Build production") |ch| _ = state.handleChar(ch);
    _ = state.handleCmd(15);
    for ("staging") |ch| _ = state.handleChar(ch);
    const action = state.handleCmd(8).rename_rex_server;
    try std.testing.expectEqual(@as(u8, 6), action.server);
    try std.testing.expectEqualStrings("Build staging", action.name);
    // The form remains until saving succeeds, so failures can be corrected.
    try std.testing.expectEqual(PickerMode.renaming, state.mode);
    _ = state.handleCmd(7);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
    try std.testing.expectEqual(@as(u8, 1), state.selected);
    try std.testing.expectEqualStrings("Build", state.servers[1].name[0..5]);
    state.selected = state.server_count; // New-server action cannot be renamed.
    _ = state.handleCmd(11);
    try std.testing.expectEqual(PickerMode.choosing_server, state.mode);
}

test "server rename panel uses the rename form and named servers retain their endpoint hint" {
    const panel = @import("session_picker_panel.zig");
    var state = SessionPickerState{ .server_count = 1 };
    state.servers[0] = .{ .index = 4, .name_len = 5, .label_len = 17 };
    @memcpy(state.servers[0].name[0..5], "Build");
    @memcpy(state.servers[0].label[0..17], "ssh://build/sockx");
    picker.create.choose(&state);
    for ([_]bool{ false, true }) |renaming| {
        if (renaming) _ = state.handleCmd(11);
        const result = try panel.renderSessionPicker(std.testing.allocator, &state, 120, 40, .{}, .{});
        defer std.testing.allocator.free(result.cells);
        var text: [2400]u8 = undefined;
        for (result.cells, 0..) |cell, i| text[i] = std.math.cast(u8, cell.char) orelse ' ';
        const rendered = text[0..result.cells.len];
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Build") != null);
        if (renaming) {
            try std.testing.expect(std.mem.indexOf(u8, rendered, "Rename Rex server") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "rename:") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "+ Connect") == null);
            try std.testing.expect(result.cursor_col != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, rendered, "ssh://build/sockx") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "^R rename") != null);
        }
    }
}
