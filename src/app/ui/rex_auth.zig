const std = @import("std");
const attyx = @import("attyx");
const terminal = @import("../terminal.zig");
const Ctx = terminal.PtyThreadCtx;
const input = @import("input.zig");
const publish = @import("publish.zig");
const picker = @import("session_picker_ui.zig");

pub fn tick(ctx: *Ctx) void {
    const state = ctx.rex orelse return;
    const prompt = state.host.auth.peek() orelse {
        if (state.auth_input.id != 0) {
            state.auth_input.clear();
            @memset(&input.g_picker_char_ring, 0);
            picker.closeSessionPicker(ctx);
        }
        return;
    };
    if (state.auth_input.id != prompt.id) {
        @import("command_palette_ui.zig").closeCommandPalette(ctx);
        @import("theme_picker_ui.zig").closeThemePicker(ctx);
        @import("tab_picker_ui.zig").closeTabPicker(ctx);
        terminal.c.g_search_active = 0;
        terminal.c.g_ai_prompt_active = 0;
        terminal.g_agent_dashboard_active = 0;
        picker.closeSessionPicker(ctx);
        @memset(&input.g_picker_char_ring, 0);
        state.auth_input.clear();
        state.auth_input.id = prompt.id;
        @atomicStore(i32, &terminal.g_session_picker_active, 1, .seq_cst);
    }
    while (true) {
        const r = @atomicLoad(u32, &input.g_picker_char_read, .seq_cst);
        if (r == @atomicLoad(u32, &input.g_picker_char_write, .seq_cst)) break;
        const cp = input.g_picker_char_ring[r % input.g_picker_char_ring.len];
        input.g_picker_char_ring[r % input.g_picker_char_ring.len] = 0;
        @atomicStore(u32, &input.g_picker_char_read, r +% 1, .seq_cst);
        state.auth_input.character(cp);
    }
    while (true) {
        const r = @atomicLoad(u32, &input.g_picker_cmd_read, .seq_cst);
        if (r == @atomicLoad(u32, &input.g_picker_cmd_write, .seq_cst)) break;
        const cmd = input.g_picker_cmd_ring[r % input.g_picker_cmd_ring.len];
        @atomicStore(u32, &input.g_picker_cmd_read, r +% 1, .seq_cst);
        switch (cmd) {
            1 => state.auth_input.backspace(),
            13 => {
                const id = state.auth_input.id;
                state.auth_input.clear();
                state.auth_input.id = id;
            },
            7, 8 => {
                state.host.auth.respond(prompt.id, if (cmd == 7) null else state.auth_input.bytes[0..state.auth_input.len]) catch {};
                state.auth_input.clear();
                @memset(&input.g_picker_char_ring, 0);
                picker.closeSessionPicker(ctx);
                return;
            },
            else => {},
        }
    }
    const mgr = ctx.overlay_mgr orelse return;
    const result = attyx.overlay_rex_auth.render(ctx.allocator, &prompt, &state.auth_input, ctx.grid_cols, ctx.grid_rows, publish.overlayThemeFromTheme(&ctx.active_theme)) catch return;
    defer ctx.allocator.free(result.cells);
    if (result.width == 0 or result.height == 0) return;
    mgr.setContent(.session_picker, result.col, result.row, result.width, result.height, result.cells) catch return;
    mgr.show(.session_picker);
    mgr.layers[@intFromEnum(attyx.overlay_mod.OverlayId.session_picker)].backdrop_alpha = 100;
    publish.publishOverlays(ctx);
}
