// Attyx — IPC subcommand parser
//
// Parses two-level CLI subcommands for IPC control:
//   attyx tab create [--cmd <cmd>]
//   attyx tab close
//   attyx focus left
//   attyx send-text "hello"
//   etc.
//
// Every subcommand supports --help / -h.
// Help text lives in cli_ipc_help.zig (split for the 600-line limit).

const std = @import("std");
const builtin = @import("builtin");
const help = @import("cli_ipc_help.zig");

pub const IpcCommand = enum {
    rex_connect,
    rex_list,
    rex_attach,
    rex_detach,
    rex_status,
    rex_auth,
    rex_create,
    rex_rename,
    rex_delete,
    rex_move,
    rex_resize,
    rex_servers,
    rex_forget,
    rex_server_rename,
    tab_create,
    tab_close,
    tab_next,
    tab_prev,
    tab_select,
    tab_move_left,
    tab_move_right,
    tab_rename,
    split_vertical,
    split_horizontal,
    split_close,
    split_rotate,
    split_zoom,
    focus_up,
    focus_down,
    focus_left,
    focus_right,
    send_keys,
    send_image,
    get_text,
    agent_send,
    agent_await,
    agent_read,
    config_reload,
    theme_set,
    scroll_to_top,
    scroll_to_bottom,
    scroll_page_up,
    scroll_page_down,
    list,
    list_tabs,
    list_splits,
    list_agents,
    watch_agents,
    popup,
    session_list,
    session_create,
    session_kill,
    session_switch,
    session_rename,
};

pub const IpcRequest = struct {
    command: IpcCommand,
    text_arg: []const u8 = "",
    cwd_arg: []const u8 = "",
    index_arg: u8 = 0,
    session_id_arg: u32 = 0,
    target_pid: ?u32 = null,
    json_output: bool = false,
    /// ANSI color for human output: auto (TTY only), always, or never.
    color_mode: ColorMode = .auto,
    wait: bool = false,
    wait_stable_ms: u32 = 0,
    background: bool = false,
    /// Global session targeting. 0 = current/attached session (default).
    target_session: u32 = 0,
    width_pct: u8 = 80,
    height_pct: u8 = 80,
    border_style: u8 = 2, // 0=single, 1=double, 2=rounded, 3=heavy, 4=none
    /// Pane targeting by stable IPC ID. 0 = active/focused (default).
    pane_id: u32 = 0,
    /// Tab targeting by 0-based index. 0xFF = active (default).
    tab_idx: u8 = 0xFF,
    /// get-text: number of trailing rows from scrollback+screen to capture.
    /// 0 = visible screen (default behavior).
    lines: u32 = 0,
    /// get-text --since: incremental-capture cursor (opaque `g<gen>.l<line>`).
    has_since: bool = false,
    since_gen: u32 = 0,
    since_line: u64 = 0,
    /// get-text --cursor-only: print just the next cursor, no text.
    cursor_only: bool = false,
    /// agent send/await options. Prompt text rides in `text_arg`.
    agent_capture: bool = false,
    agent_tokens: bool = false,
    agent_timeout_s: u32 = 0, // 0 = default
    agent_submit_key: []const u8 = "", // "" = {Enter}
    agent_offset: u32 = 0, // agent read: messages back from the last (0 = last)
    agent_count: u32 = 1, // agent read: how many messages to return, ending at offset
    agent_await_state: AwaitState = .idle,
};

pub const AwaitState = enum { idle, input, any };
pub const ColorMode = enum { auto, always, never };

/// Incremental-capture cursor: an opaque ASCII token `g<gen>.l<line>`. The client
/// treats it as a blob; only the CLI/MCP arg parsers and the server decode it.
pub const Cursor = struct {
    gen: u32 = 0,
    line: u64 = 0,

    /// Format into `buf`, returns the slice. Buffer should be >= 32 bytes.
    pub fn format(self: Cursor, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "g{d}.l{d}", .{ self.gen, self.line }) catch "g0.l0";
    }

    /// Parse `g<gen>.l<line>`. An empty token means "seed from now" → null (the
    /// caller treats null as has_since with gen/line 0, i.e. no prior cursor).
    pub fn parse(tok: []const u8) ?Cursor {
        if (tok.len < 4 or tok[0] != 'g') return null;
        const dot = std.mem.indexOfScalar(u8, tok, '.') orelse return null;
        if (dot + 1 >= tok.len or tok[dot + 1] != 'l') return null;
        const gen = std.fmt.parseInt(u32, tok[1..dot], 10) catch return null;
        const line = std.fmt.parseInt(u64, tok[dot + 2 ..], 10) catch return null;
        return .{ .gen = gen, .line = line };
    }
};

/// Returns true if the string looks like a filesystem path rather than a plain name.
/// Matches: contains '/', starts with '.', '~', or is absolute.
pub fn looksLikePath(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '/' or s[0] == '~' or s[0] == '.') return true;
    return std.mem.indexOfScalar(u8, s, '/') != null;
}

pub fn isDirectory(path: []const u8) bool {
    // Handle ~ expansion for home directory
    if (path.len > 0 and path[0] == '~') {
        const home = if (comptime builtin.os.tag == .windows) return false else std.posix.getenv("HOME") orelse return false;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const rest = if (path.len > 1) path[1..] else "";
        if (home.len + rest.len >= buf.len) return false;
        @memcpy(buf[0..home.len], home);
        @memcpy(buf[home.len .. home.len + rest.len], rest);
        const full = buf[0 .. home.len + rest.len];
        const stat = std.fs.cwd().statFile(full) catch return false;
        return stat.kind == .directory;
    }
    const stat = std.fs.cwd().statFile(path) catch return false;
    return stat.kind == .directory;
}

pub fn fatal(msg: []const u8) noreturn {
    std.debug.print("error: {s}\n", .{msg});
    std.process.exit(1);
}

pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

pub fn showHelp(comptime text: []const u8) noreturn {
    std.fs.File.stderr().writeAll(text) catch {};
    std.process.exit(0);
}

pub fn printHelp(comptime text: []const u8) void {
    std.fs.File.stderr().writeAll(text) catch {};
}

/// Parse --pane/-p argument: a flat stable IPC ID (e.g. "5").
pub fn parsePaneArg(arg: []const u8, result: *IpcRequest) void {
    result.pane_id = std.fmt.parseInt(u32, arg, 10) catch fatal("--pane: invalid pane ID");
    if (result.pane_id == 0) fatal("--pane: pane ID must be >= 1");
}

/// Check if any arg after `start` is --help / -h.
pub fn hasHelp(args: []const [:0]const u8, start: usize) bool {
    for (args[start + 1 ..]) |a| {
        if (isHelp(a)) return true;
    }
    return false;
}

pub fn printUsage() void {
    printHelp(help.top_level);
}

/// Parse IPC subcommands. Returns null on unrecognized input (after printing help).
pub fn parse(args: []const [:0]const u8) ?IpcRequest {
    if (args.len < 2) {
        printUsage();
        return null;
    }

    var target_pid: ?u32 = null;
    var json_output: bool = false;
    var color_mode: ColorMode = .auto;
    var target_session: u32 = 0;

    // Global flags (--target, --json, -s/--session) are position-independent:
    // strip them from argv wherever they appear, capturing their values, then
    // dispatch on what's left. This lets `attyx send-text "hi" -s 3` and
    // `attyx -s 3 send-text "hi"` behave identically.
    var fbuf: [128][:0]const u8 = undefined;
    var flen: usize = 0;
    fbuf[flen] = args[0]; // keep argv[0] (program name)
    flen += 1;
    var fi: usize = 1;
    while (fi < args.len) {
        const a = args[fi];
        if (std.mem.eql(u8, a, "--target")) {
            if (fi + 1 >= args.len) fatal("--target requires a PID value");
            target_pid = std.fmt.parseInt(u32, args[fi + 1], 10) catch fatal("invalid --target PID");
            fi += 2;
        } else if (std.mem.eql(u8, a, "--session") or std.mem.eql(u8, a, "-s")) {
            if (fi + 1 >= args.len) fatal("--session requires a session ID");
            target_session = std.fmt.parseInt(u32, args[fi + 1], 10) catch fatal("invalid --session ID");
            fi += 2;
        } else if (std.mem.eql(u8, a, "--json")) {
            json_output = true;
            fi += 1;
        } else if (std.mem.eql(u8, a, "--color")) {
            color_mode = .always;
            fi += 1;
        } else if (std.mem.eql(u8, a, "--no-color")) {
            color_mode = .never;
            fi += 1;
        } else {
            if (flen < fbuf.len) {
                fbuf[flen] = a;
                flen += 1;
            }
            fi += 1;
        }
    }
    const fargs = fbuf[0..flen];

    if (fargs.len < 2) {
        printUsage();
        return null;
    }

    const start: usize = 1;
    const sub = fargs[start];

    if (isHelp(sub)) showHelp(help.top_level);

    const result: ?IpcRequest = blk: {
        if (std.mem.eql(u8, sub, "rex")) break :blk @import("cli_rex.zig").parse(fargs[start + 1 ..]);
        if (std.mem.eql(u8, sub, "tab")) break :blk @import("cli_ipc_commands.zig").parseTab(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "split")) break :blk @import("cli_ipc_commands.zig").parseSplit(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "focus")) break :blk @import("cli_ipc_commands.zig").parseFocus(fargs, start, target_pid, json_output);

        if (std.mem.eql(u8, sub, "send-keys") or std.mem.eql(u8, sub, "send-text")) {
            if (hasHelp(fargs, start)) showHelp(help.send_keys);
            break :blk @import("cli_ipc_commands.zig").parseSendText(fargs, start, target_pid, json_output);
        }
        if (std.mem.eql(u8, sub, "get-text")) {
            if (hasHelp(fargs, start)) showHelp(help.get_text);
            var gt_result = IpcRequest{ .command = .get_text, .target_pid = target_pid, .json_output = json_output };
            var gi = start + 1;
            while (gi < fargs.len) {
                if (std.mem.eql(u8, fargs[gi], "--pane") or std.mem.eql(u8, fargs[gi], "-p")) {
                    if (gi + 1 >= fargs.len) fatal("--pane requires a pane ID");
                    gi += 1;
                    parsePaneArg(fargs[gi], &gt_result);
                } else if (std.mem.eql(u8, fargs[gi], "--lines") or std.mem.eql(u8, fargs[gi], "-n")) {
                    if (gi + 1 >= fargs.len) fatal("--lines requires a count");
                    gi += 1;
                    const n = std.fmt.parseInt(u32, fargs[gi], 10) catch fatal("--lines: invalid count");
                    if (n == 0) fatal("--lines: count must be >= 1");
                    gt_result.lines = n;
                } else if (std.mem.eql(u8, fargs[gi], "--since")) {
                    if (gi + 1 >= fargs.len) fatal("--since requires a cursor (use \"\" to seed)");
                    gi += 1;
                    gt_result.has_since = true;
                    const tok = fargs[gi];
                    if (tok.len > 0) {
                        const c = Cursor.parse(tok) orelse fatal("--since: malformed cursor token");
                        gt_result.since_gen = c.gen;
                        gt_result.since_line = c.line;
                    }
                } else if (std.mem.eql(u8, fargs[gi], "--cursor-only")) {
                    gt_result.cursor_only = true;
                }
                gi += 1;
            }
            break :blk gt_result;
        }
        if (std.mem.eql(u8, sub, "reload")) {
            if (hasHelp(fargs, start)) showHelp(help.reload);
            break :blk .{ .command = .config_reload, .target_pid = target_pid, .json_output = json_output };
        }
        if (std.mem.eql(u8, sub, "theme")) {
            if (hasHelp(fargs, start)) showHelp(help.theme);
            if (start + 1 >= fargs.len) {
                printHelp(help.theme);
                break :blk null;
            }
            break :blk .{ .command = .theme_set, .text_arg = fargs[start + 1], .target_pid = target_pid, .json_output = json_output };
        }
        if (std.mem.eql(u8, sub, "send-image")) {
            if (hasHelp(fargs, start)) showHelp(help.send_image);
            var si = IpcRequest{ .command = .send_image, .target_pid = target_pid, .json_output = json_output };
            var path: []const u8 = "";
            var gi = start + 1;
            while (gi < fargs.len) : (gi += 1) {
                if (std.mem.eql(u8, fargs[gi], "--pane") or std.mem.eql(u8, fargs[gi], "-p")) {
                    if (gi + 1 >= fargs.len) fatal("--pane requires a pane ID");
                    gi += 1;
                    parsePaneArg(fargs[gi], &si);
                } else if (path.len == 0) {
                    path = fargs[gi];
                }
            }
            if (path.len == 0) {
                printHelp(help.send_image);
                break :blk null;
            }
            si.text_arg = path;
            break :blk si;
        }
        if (std.mem.eql(u8, sub, "scroll-to")) break :blk @import("cli_ipc_commands.zig").parseScrollTo(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "popup")) break :blk @import("cli_ipc_commands.zig").parsePopup(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "list")) break :blk @import("cli_ipc_commands.zig").parseList(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "watch")) break :blk @import("cli_ipc_commands.zig").parseWatch(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "session")) break :blk @import("cli_ipc_commands.zig").parseSession(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "agent")) break :blk @import("cli_ipc_commands.zig").parseAgent(fargs, start, target_pid, json_output);
        if (std.mem.eql(u8, sub, "run")) {
            if (hasHelp(fargs, start)) showHelp(help.run);
            if (start + 1 >= fargs.len) {
                printHelp(help.run);
                break :blk null;
            }
            var run_cmd: []const u8 = "";
            var run_wait = false;
            var ri = start + 1;
            while (ri < fargs.len) {
                if (std.mem.eql(u8, fargs[ri], "--wait") or std.mem.eql(u8, fargs[ri], "-w")) {
                    run_wait = true;
                } else if (run_cmd.len == 0) {
                    run_cmd = fargs[ri];
                }
                ri += 1;
            }
            if (run_cmd.len == 0) {
                printHelp(help.run);
                break :blk null;
            }
            break :blk .{ .command = .tab_create, .text_arg = run_cmd, .target_pid = target_pid, .json_output = json_output, .wait = run_wait };
        }

        std.debug.print("error: unknown command '{s}'\n\n", .{sub});
        printUsage();
        break :blk null;
    };

    // Apply global session targeting to the parsed result
    if (result) |r| {
        var req = r;
        req.target_pid = target_pid;
        req.json_output = json_output;
        req.target_session = target_session;
        req.color_mode = color_mode;
        return req;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tab
// ---------------------------------------------------------------------------

test "tab close parses user numbering to zero-based tab index" {
    const args = [_][:0]const u8{ "attyx", "tab", "close", "3" };
    const parsed = parse(&args).?;

    try std.testing.expectEqual(IpcCommand.tab_close, parsed.command);
    try std.testing.expectEqual(@as(u8, 2), parsed.tab_idx);
}

test "list agents maps to list_agents and carries --json" {
    const args = [_][:0]const u8{ "attyx", "list", "agents", "--json" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.list_agents, parsed.command);
    try std.testing.expect(parsed.json_output);
}

test "watch agents maps to watch_agents" {
    const args = [_][:0]const u8{ "attyx", "watch", "agents" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.watch_agents, parsed.command);
}

test "send-image maps path and pane" {
    const args = [_][:0]const u8{ "attyx", "send-image", "/tmp/a.png", "-p", "3" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.send_image, parsed.command);
    try std.testing.expectEqualStrings("/tmp/a.png", parsed.text_arg);
    try std.testing.expectEqual(@as(u32, 3), parsed.pane_id);
}

test "list agents -p sets pane filter" {
    const args = [_][:0]const u8{ "attyx", "list", "agents", "-p", "3" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.list_agents, parsed.command);
    try std.testing.expectEqual(@as(u32, 3), parsed.pane_id);
}

test "watch agents -p sets pane filter" {
    const args = [_][:0]const u8{ "attyx", "watch", "agents", "-p", "7" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.watch_agents, parsed.command);
    try std.testing.expectEqual(@as(u32, 7), parsed.pane_id);
}

test "list agents -s carries target session and pane filter" {
    const args = [_][:0]const u8{ "attyx", "-s", "3", "list", "agents", "-p", "5" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.list_agents, parsed.command);
    try std.testing.expectEqual(@as(u32, 3), parsed.target_session);
    try std.testing.expectEqual(@as(u32, 5), parsed.pane_id);
}

test "watch agents -s carries target session" {
    const args = [_][:0]const u8{ "attyx", "watch", "agents", "-s", "4" };
    const parsed = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.watch_agents, parsed.command);
    try std.testing.expectEqual(@as(u32, 4), parsed.target_session);
}

test "Cursor token round-trips and rejects malformed input" {
    var buf: [32]u8 = undefined;
    const tok = (Cursor{ .gen = 3, .line = 10581 }).format(&buf);
    try std.testing.expectEqualStrings("g3.l10581", tok);
    const c = Cursor.parse(tok).?;
    try std.testing.expectEqual(@as(u32, 3), c.gen);
    try std.testing.expectEqual(@as(u64, 10581), c.line);
    try std.testing.expect(Cursor.parse("") == null);
    try std.testing.expect(Cursor.parse("garbage") == null);
    try std.testing.expect(Cursor.parse("g3") == null);
    try std.testing.expect(Cursor.parse("g3.x5") == null);
}

test "get-text --since parses cursor and --cursor-only" {
    const args = [_][:0]const u8{ "attyx", "get-text", "-p", "3", "--since", "g2.l40", "--cursor-only" };
    const r = parse(&args).?;
    try std.testing.expectEqual(IpcCommand.get_text, r.command);
    try std.testing.expect(r.has_since);
    try std.testing.expectEqual(@as(u32, 2), r.since_gen);
    try std.testing.expectEqual(@as(u64, 40), r.since_line);
    try std.testing.expect(r.cursor_only);
    try std.testing.expectEqual(@as(u32, 3), r.pane_id);

    // Empty token seeds (has_since true, gen/line 0).
    const args2 = [_][:0]const u8{ "attyx", "get-text", "--since", "" };
    const r2 = parse(&args2).?;
    try std.testing.expect(r2.has_since and r2.since_line == 0);
}
