const std = @import("std");
const protocol = @import("protocol.zig");
const unescapeKeys = @import("keys.zig").unescapeKeys;

pub fn buildRequest(buf: []u8, parsed: @import("../config/cli_ipc.zig").IpcRequest) ![]u8 {
    return switch (parsed.command) {
        .rex_servers => protocol.encodeMessage(buf, .rex_servers, ""),
        .rex_forget => protocol.encodeMessage(buf, .rex_forget, parsed.text_arg),
        .rex_connect => protocol.encodeMessage(buf, .rex_connect, parsed.text_arg),
        .rex_list => protocol.encodeMessage(buf, .rex_list, ""),
        .rex_attach => protocol.encodeMessage(buf, .rex_attach, parsed.text_arg),
        .rex_detach => protocol.encodeMessage(buf, .rex_detach, ""),
        .rex_create => protocol.encodeMessage(buf, .rex_create, parsed.text_arg),
        .rex_delete => protocol.encodeMessage(buf, .rex_delete, parsed.text_arg),
        .rex_move => protocol.encodeMessage(buf, .rex_move, parsed.text_arg),
        .rex_resize => protocol.encodeMessage(buf, .rex_resize, parsed.text_arg),
        .rex_server_rename => blk: {
            var json_buf: [1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&json_buf);
            try std.json.Stringify.value(.{ .endpoint = parsed.text_arg, .name = parsed.cwd_arg }, .{}, &writer);
            break :blk protocol.encodeMessage(buf, .rex_server_rename, writer.buffered());
        },
        .rex_rename => blk: {
            var json_buf: [1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&json_buf);
            try std.json.Stringify.value(.{ .id = parsed.text_arg, .label = parsed.cwd_arg }, .{}, &writer);
            break :blk protocol.encodeMessage(buf, .rex_rename, writer.buffered());
        },
        .rex_auth => blk: {
            if (!std.mem.eql(u8, parsed.text_arg, "-")) break :blk protocol.encodeMessage(buf, .rex_auth, parsed.text_arg);
            var secret: [4096]u8 = undefined;
            defer std.crypto.secureZero(u8, &secret);
            const len = try std.fs.File.stdin().readAll(&secret);
            if (len == secret.len) return error.InvalidRexAuthentication;
            break :blk protocol.encodeMessage(buf, .rex_auth, secret[0..len]);
        },
        .rex_status => protocol.encodeMessage(buf, .rex_status, ""),
        // agent send/await are client-side orchestration, never a single wire
        // request — client.run routes them to client_agent before buildRequest.
        .agent_send, .agent_await, .agent_read => error.UnsupportedCommand,
        .tab_create => protocol.encodeMessage(buf, if (parsed.wait) .tab_create_wait else .tab_create, parsed.text_arg),
        .tab_close => blk: {
            if (parsed.tab_idx != 0xFF) {
                break :blk protocol.encodeMessage(buf, .tab_close_targeted, &.{parsed.tab_idx});
            }
            break :blk protocol.encodeMessage(buf, .tab_close, "");
        },
        .tab_next => protocol.encodeMessage(buf, .tab_next, ""),
        .tab_prev => protocol.encodeMessage(buf, .tab_prev, ""),
        .tab_select => protocol.encodeMessage(buf, .tab_select, &.{parsed.index_arg}),
        .tab_move_left => protocol.encodeMessage(buf, .tab_move_left, ""),
        .tab_move_right => protocol.encodeMessage(buf, .tab_move_right, ""),
        .tab_rename => blk: {
            if (parsed.tab_idx != 0xFF) {
                var payload_buf: [258]u8 = undefined;
                payload_buf[0] = parsed.tab_idx;
                const nlen = @min(parsed.text_arg.len, payload_buf.len - 1);
                @memcpy(payload_buf[1 .. 1 + nlen], parsed.text_arg[0..nlen]);
                break :blk protocol.encodeMessage(buf, .tab_rename_targeted, payload_buf[0 .. 1 + nlen]);
            }
            break :blk protocol.encodeMessage(buf, .tab_rename, parsed.text_arg);
        },
        .split_vertical => protocol.encodeMessage(buf, if (parsed.wait) .split_vertical_wait else .split_vertical, parsed.text_arg),
        .split_horizontal => protocol.encodeMessage(buf, if (parsed.wait) .split_horizontal_wait else .split_horizontal, parsed.text_arg),
        .split_close => blk: {
            if (parsed.pane_id != 0) {
                var payload: [4]u8 = undefined;
                std.mem.writeInt(u32, &payload, parsed.pane_id, .little);
                break :blk protocol.encodeMessage(buf, .pane_close_targeted, &payload);
            }
            break :blk protocol.encodeMessage(buf, .pane_close, "");
        },
        .split_rotate => blk: {
            if (parsed.pane_id != 0) {
                var payload: [4]u8 = undefined;
                std.mem.writeInt(u32, &payload, parsed.pane_id, .little);
                break :blk protocol.encodeMessage(buf, .pane_rotate_targeted, &payload);
            }
            break :blk protocol.encodeMessage(buf, .pane_rotate, "");
        },
        .split_zoom => blk: {
            if (parsed.pane_id != 0) {
                var payload: [4]u8 = undefined;
                std.mem.writeInt(u32, &payload, parsed.pane_id, .little);
                break :blk protocol.encodeMessage(buf, .pane_zoom_targeted, &payload);
            }
            break :blk protocol.encodeMessage(buf, .pane_zoom_toggle, "");
        },
        .focus_up => protocol.encodeMessage(buf, .focus_up, ""),
        .focus_down => protocol.encodeMessage(buf, .focus_down, ""),
        .focus_left => protocol.encodeMessage(buf, .focus_left, ""),
        .focus_right => protocol.encodeMessage(buf, .focus_right, ""),
        .send_keys => blk: {
            // Process C-style escape sequences: \n \t \x03 \\ etc.
            var esc_buf: [4096]u8 = undefined;
            const processed = unescapeKeys(parsed.text_arg, &esc_buf);

            // Pane-targeted variant: prepend [pane_id:u32 LE] to payload
            if (parsed.pane_id != 0) {
                var payload_buf: [4100]u8 = undefined;
                std.mem.writeInt(u32, payload_buf[0..4], parsed.pane_id, .little);
                const plen = @min(processed.len, payload_buf.len - 4);
                @memcpy(payload_buf[4 .. 4 + plen], processed[0..plen]);
                break :blk protocol.encodeMessage(buf, .send_keys_pane, payload_buf[0 .. 4 + plen]);
            }

            break :blk protocol.encodeMessage(buf, .send_keys, processed);
        },
        // payload: [pane_id:u32 LE (0=active)][utf8 file path]. The path is
        // sent verbatim — quoting + bracketed-paste wrapping happen in the
        // instance handler, which knows the target pane's paste mode.
        .send_image => blk: {
            var payload_buf: [4 + 4080]u8 = undefined;
            std.mem.writeInt(u32, payload_buf[0..4], parsed.pane_id, .little);
            const plen = @min(parsed.text_arg.len, payload_buf.len - 4);
            @memcpy(payload_buf[4 .. 4 + plen], parsed.text_arg[0..plen]);
            break :blk protocol.encodeMessage(buf, .send_image, payload_buf[0 .. 4 + plen]);
        },
        .get_text => blk: {
            if (parsed.has_since) {
                // [pane_id:u32][gen:u32][line:u64][lines:u32]
                var payload: [20]u8 = undefined;
                std.mem.writeInt(u32, payload[0..4], parsed.pane_id, .little);
                std.mem.writeInt(u32, payload[4..8], parsed.since_gen, .little);
                std.mem.writeInt(u64, payload[8..16], parsed.since_line, .little);
                std.mem.writeInt(u32, payload[16..20], parsed.lines, .little);
                break :blk protocol.encodeMessage(buf, .get_text_since, &payload);
            }
            if (parsed.pane_id != 0) {
                var payload: [8]u8 = undefined;
                std.mem.writeInt(u32, payload[0..4], parsed.pane_id, .little);
                if (parsed.lines > 0) {
                    std.mem.writeInt(u32, payload[4..8], parsed.lines, .little);
                    break :blk protocol.encodeMessage(buf, .get_text_pane, payload[0..8]);
                }
                break :blk protocol.encodeMessage(buf, .get_text_pane, payload[0..4]);
            }
            if (parsed.lines > 0) {
                var payload: [4]u8 = undefined;
                std.mem.writeInt(u32, &payload, parsed.lines, .little);
                break :blk protocol.encodeMessage(buf, .get_text, &payload);
            }
            break :blk protocol.encodeMessage(buf, .get_text, "");
        },
        .config_reload => protocol.encodeMessage(buf, .config_reload, ""),
        .theme_set => protocol.encodeMessage(buf, .theme_set, parsed.text_arg),
        .scroll_to_top => protocol.encodeMessage(buf, .scroll_to_top, ""),
        .scroll_to_bottom => protocol.encodeMessage(buf, .scroll_to_bottom, ""),
        .scroll_page_up => protocol.encodeMessage(buf, .scroll_page_up, ""),
        .scroll_page_down => protocol.encodeMessage(buf, .scroll_page_down, ""),
        .list => protocol.encodeMessage(buf, .list, ""),
        .list_tabs => protocol.encodeMessage(buf, .list_tabs, ""),
        .list_splits => protocol.encodeMessage(buf, .list_splits, ""),
        // Payload: [format:u8][pane_filter:u32 LE]. format 1 = JSON, else TSV;
        // pane_filter 0 = all agents.
        .list_agents => blk: {
            var payload: [5]u8 = undefined;
            payload[0] = if (parsed.json_output) 1 else 0;
            std.mem.writeInt(u32, payload[1..5], parsed.pane_id, .little);
            break :blk protocol.encodeMessage(buf, .list_agents, &payload);
        },
        .watch_agents => protocol.encodeMessage(buf, .watch_agents, ""),
        .popup => blk: {
            // Payload: [width_pct:u8][height_pct:u8][border_style:u8][command...]
            // Clamp command to max_payload - 3 bytes for the option header
            const queue_mod = @import("queue.zig");
            const max_cmd = queue_mod.max_payload - 3;
            var payload_buf: [queue_mod.max_payload]u8 = undefined;
            payload_buf[0] = parsed.width_pct;
            payload_buf[1] = parsed.height_pct;
            payload_buf[2] = parsed.border_style;
            const cmd_len = @min(parsed.text_arg.len, max_cmd);
            @memcpy(payload_buf[3 .. 3 + cmd_len], parsed.text_arg[0..cmd_len]);
            break :blk protocol.encodeMessage(buf, .popup, payload_buf[0 .. 3 + cmd_len]);
        },
        .session_list => protocol.encodeMessage(buf, .session_list, ""),
        .session_create => blk: {
            // Payload: [flags:u8][cwd_len:u16 LE][cwd...][name...]
            // flags bit 0 = background (don't switch to new session)
            // Reserve 5 bytes for session envelope so total stays within max_payload.
            const queue_mod = @import("queue.zig");
            const header_overhead: usize = 3; // flags + cwd_len
            const envelope_overhead: usize = 5;
            const effective_max: usize = queue_mod.max_payload - envelope_overhead;
            var payload_buf: [queue_mod.max_payload]u8 = undefined;
            payload_buf[0] = if (parsed.background) 0x01 else 0x00;
            const max_cwd: usize = effective_max - header_overhead;
            const cwd_len: u16 = @intCast(@min(parsed.cwd_arg.len, max_cwd));
            std.mem.writeInt(u16, payload_buf[1..3], cwd_len, .little);
            @memcpy(payload_buf[3 .. 3 + cwd_len], parsed.cwd_arg[0..cwd_len]);
            const name_off: usize = header_overhead + cwd_len;
            const name_max: usize = if (effective_max > name_off) effective_max - name_off else 0;
            const name_len: usize = @min(parsed.text_arg.len, name_max);
            @memcpy(payload_buf[name_off .. name_off + name_len], parsed.text_arg[0..name_len]);
            break :blk protocol.encodeMessage(buf, .session_create, payload_buf[0 .. name_off + name_len]);
        },
        .session_kill => blk: {
            var payload: [4]u8 = undefined;
            std.mem.writeInt(u32, &payload, parsed.session_id_arg, .little);
            break :blk protocol.encodeMessage(buf, .session_kill, &payload);
        },
        .session_switch => blk: {
            var payload: [4]u8 = undefined;
            std.mem.writeInt(u32, &payload, parsed.session_id_arg, .little);
            break :blk protocol.encodeMessage(buf, .session_switch, &payload);
        },
        .session_rename => protocol.encodeSessionRename(buf, parsed.session_id_arg, parsed.text_arg),
    };
}
