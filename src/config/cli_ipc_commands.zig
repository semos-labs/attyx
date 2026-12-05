const std = @import("std");
const parent = @import("cli_ipc.zig");
const help = @import("cli_ipc_help.zig");
const IpcRequest = parent.IpcRequest;
const fatal = parent.fatal;
const isHelp = parent.isHelp;
const showHelp = parent.showHelp;
const printHelp = parent.printHelp;
const parsePaneArg = parent.parsePaneArg;
const hasHelp = parent.hasHelp;
const looksLikePath = parent.looksLikePath;
const isDirectory = parent.isDirectory;

pub fn parseTab(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.tab);
        printHelp(help.tab);
        return null;
    }
    const action = args[start + 1];
    if (std.mem.eql(u8, action, "create")) {
        if (hasHelp(args, start + 1)) showHelp(help.tab_create);
        var cmd: []const u8 = "";
        var wait = false;
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "--cmd")) {
                if (i + 1 < args.len) {
                    cmd = args[i + 1];
                    i += 2;
                } else i += 1;
            } else if (std.mem.eql(u8, args[i], "--wait") or std.mem.eql(u8, args[i], "-w")) {
                wait = true;
                i += 1;
            } else i += 1;
        }
        return .{ .command = .tab_create, .text_arg = cmd, .target_pid = target_pid, .json_output = json_output, .wait = wait };
    } else if (std.mem.eql(u8, action, "close") or std.mem.eql(u8, action, "kill")) {
        var result = IpcRequest{ .command = .tab_close, .target_pid = target_pid, .json_output = json_output };
        if (start + 2 < args.len) {
            const tab_arg = args[start + 2];
            const n = std.fmt.parseInt(u8, tab_arg, 10) catch fatal("tab number must be an integer");
            if (n < 1) fatal("tab number must be >= 1");
            result.tab_idx = n - 1;
        }
        return result;
    } else if (std.mem.eql(u8, action, "next")) {
        return .{ .command = .tab_next, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "prev")) {
        return .{ .command = .tab_prev, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "select")) {
        if (hasHelp(args, start + 1)) showHelp(help.tab_select);
        if (start + 2 >= args.len) {
            printHelp(help.tab_select);
            return null;
        }
        const idx = std.fmt.parseInt(u8, args[start + 2], 10) catch fatal("tab index must be 1-9");
        if (idx < 1 or idx > 9) fatal("tab index must be 1-9");
        return .{ .command = .tab_select, .index_arg = idx, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "move")) {
        if (start + 2 >= args.len or isHelp(args[start + 2])) {
            if (start + 2 < args.len and isHelp(args[start + 2])) showHelp(help.tab_move);
            printHelp(help.tab_move);
            return null;
        }
        const dir = args[start + 2];
        if (std.mem.eql(u8, dir, "left")) return .{ .command = .tab_move_left, .target_pid = target_pid, .json_output = json_output };
        if (std.mem.eql(u8, dir, "right")) return .{ .command = .tab_move_right, .target_pid = target_pid, .json_output = json_output };
        std.debug.print("error: unknown direction '{s}'\n\n", .{dir});
        printHelp(help.tab_move);
        return null;
    } else if (std.mem.eql(u8, action, "rename")) {
        if (hasHelp(args, start + 1)) showHelp(help.tab_rename);
        if (start + 2 >= args.len) {
            printHelp(help.tab_rename);
            return null;
        }
        // Try: tab rename <N> <name>  or  tab rename <name>
        if (start + 3 < args.len) {
            if (std.fmt.parseInt(u8, args[start + 2], 10)) |n| {
                if (n < 1) fatal("tab number must be >= 1");
                return .{ .command = .tab_rename, .tab_idx = n - 1, .text_arg = args[start + 3], .target_pid = target_pid, .json_output = json_output };
            } else |_| {}
        }
        return .{ .command = .tab_rename, .text_arg = args[start + 2], .target_pid = target_pid, .json_output = json_output };
    }
    std.debug.print("error: unknown tab command '{s}'\n\n", .{action});
    printHelp(help.tab);
    return null;
}

// ---------------------------------------------------------------------------
// Split
// ---------------------------------------------------------------------------

pub fn parseSplit(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.split);
        printHelp(help.split);
        return null;
    }
    const action = args[start + 1];
    if (std.mem.eql(u8, action, "vertical") or std.mem.eql(u8, action, "v")) {
        if (hasHelp(args, start + 1)) showHelp(help.split_create);
        var cmd: []const u8 = "";
        var wait = false;
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "--cmd")) {
                if (i + 1 < args.len) {
                    cmd = args[i + 1];
                    i += 2;
                } else i += 1;
            } else if (std.mem.eql(u8, args[i], "--wait") or std.mem.eql(u8, args[i], "-w")) {
                wait = true;
                i += 1;
            } else i += 1;
        }
        return .{ .command = .split_vertical, .text_arg = cmd, .target_pid = target_pid, .json_output = json_output, .wait = wait };
    } else if (std.mem.eql(u8, action, "horizontal") or std.mem.eql(u8, action, "h")) {
        if (hasHelp(args, start + 1)) showHelp(help.split_create);
        var cmd: []const u8 = "";
        var wait = false;
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "--cmd")) {
                if (i + 1 < args.len) {
                    cmd = args[i + 1];
                    i += 2;
                } else i += 1;
            } else if (std.mem.eql(u8, args[i], "--wait") or std.mem.eql(u8, args[i], "-w")) {
                wait = true;
                i += 1;
            } else i += 1;
        }
        return .{ .command = .split_horizontal, .text_arg = cmd, .target_pid = target_pid, .json_output = json_output, .wait = wait };
    } else if (std.mem.eql(u8, action, "close") or std.mem.eql(u8, action, "kill")) {
        var result = IpcRequest{ .command = .split_close, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) {
            if ((std.mem.eql(u8, args[i], "--pane") or std.mem.eql(u8, args[i], "-p")) and i + 1 < args.len) {
                i += 1;
                parsePaneArg(args[i], &result);
            }
            i += 1;
        }
        return result;
    } else if (std.mem.eql(u8, action, "rotate")) {
        var result = IpcRequest{ .command = .split_rotate, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) {
            if ((std.mem.eql(u8, args[i], "--pane") or std.mem.eql(u8, args[i], "-p")) and i + 1 < args.len) {
                i += 1;
                parsePaneArg(args[i], &result);
            }
            i += 1;
        }
        return result;
    } else if (std.mem.eql(u8, action, "zoom")) {
        var result = IpcRequest{ .command = .split_zoom, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) {
            if ((std.mem.eql(u8, args[i], "--pane") or std.mem.eql(u8, args[i], "-p")) and i + 1 < args.len) {
                i += 1;
                parsePaneArg(args[i], &result);
            }
            i += 1;
        }
        return result;
    }
    std.debug.print("error: unknown split command '{s}'\n\n", .{action});
    printHelp(help.split);
    return null;
}

// ---------------------------------------------------------------------------
// Focus
// ---------------------------------------------------------------------------

pub fn parseFocus(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.focus);
        printHelp(help.focus);
        return null;
    }
    const dir = args[start + 1];
    if (std.mem.eql(u8, dir, "up")) return .{ .command = .focus_up, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, dir, "down")) return .{ .command = .focus_down, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, dir, "left")) return .{ .command = .focus_left, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, dir, "right")) return .{ .command = .focus_right, .target_pid = target_pid, .json_output = json_output };
    std.debug.print("error: unknown direction '{s}'\n\n", .{dir});
    printHelp(help.focus);
    return null;
}

// ---------------------------------------------------------------------------
// Send text / keys
// ---------------------------------------------------------------------------

pub fn parseSendText(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    var result = IpcRequest{
        .command = .send_keys,
        .target_pid = target_pid,
        .json_output = json_output,
    };

    var i = start + 1;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--pane") or std.mem.eql(u8, arg, "-p")) {
            if (i + 1 >= args.len) fatal("--pane requires a pane ID");
            i += 1;
            parsePaneArg(args[i], &result);
        } else if (std.mem.eql(u8, arg, "--wait-stable")) {
            // Optional ms argument (default 300ms)
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(u32, args[i + 1], 10)) |ms| {
                    result.wait_stable_ms = ms;
                    i += 1;
                } else |_| {
                    result.wait_stable_ms = 300;
                }
            } else {
                result.wait_stable_ms = 300;
            }
        } else if (result.text_arg.len == 0) {
            result.text_arg = arg;
        }
        i += 1;
    }

    if (result.text_arg.len == 0) {
        printHelp(help.send_keys);
        return null;
    }
    return result;
}

// ---------------------------------------------------------------------------
// Scroll-to
// ---------------------------------------------------------------------------

pub fn parseScrollTo(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.scroll_to);
        printHelp(help.scroll_to);
        return null;
    }
    const pos = args[start + 1];
    if (std.mem.eql(u8, pos, "top")) return .{ .command = .scroll_to_top, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, pos, "bottom")) return .{ .command = .scroll_to_bottom, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, pos, "page-up")) return .{ .command = .scroll_page_up, .target_pid = target_pid, .json_output = json_output };
    if (std.mem.eql(u8, pos, "page-down")) return .{ .command = .scroll_page_down, .target_pid = target_pid, .json_output = json_output };
    std.debug.print("error: unknown position '{s}'\n\n", .{pos});
    printHelp(help.scroll_to);
    return null;
}

// ---------------------------------------------------------------------------
// Popup
// ---------------------------------------------------------------------------

pub fn parsePopup(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.popup);
        printHelp(help.popup);
        return null;
    }

    var result = IpcRequest{
        .command = .popup,
        .target_pid = target_pid,
        .json_output = json_output,
    };

    var i = start + 1;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--width") or std.mem.eql(u8, arg, "-w")) {
            if (i + 1 >= args.len) fatal("--width requires a value (1-100)");
            i += 1;
            result.width_pct = std.fmt.parseInt(u8, args[i], 10) catch fatal("--width must be 1-100");
            if (result.width_pct < 1 or result.width_pct > 100) fatal("--width must be 1-100");
        } else if (std.mem.eql(u8, arg, "--height")) {
            if (i + 1 >= args.len) fatal("--height requires a value (1-100)");
            i += 1;
            result.height_pct = std.fmt.parseInt(u8, args[i], 10) catch fatal("--height must be 1-100");
            if (result.height_pct < 1 or result.height_pct > 100) fatal("--height must be 1-100");
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            showHelp(help.popup);
        } else if (std.mem.eql(u8, arg, "--border") or std.mem.eql(u8, arg, "-b")) {
            if (i + 1 >= args.len) fatal("--border requires a value");
            i += 1;
            const bs = args[i];
            if (std.mem.eql(u8, bs, "single")) {
                result.border_style = 0;
            } else if (std.mem.eql(u8, bs, "double")) {
                result.border_style = 1;
            } else if (std.mem.eql(u8, bs, "rounded")) {
                result.border_style = 2;
            } else if (std.mem.eql(u8, bs, "heavy")) {
                result.border_style = 3;
            } else if (std.mem.eql(u8, bs, "none")) {
                result.border_style = 4;
            } else {
                fatal("--border must be single, double, rounded, heavy, or none");
            }
        } else if (result.text_arg.len == 0) {
            result.text_arg = arg;
        } else {
            std.debug.print("error: unexpected argument '{s}'\n\n", .{arg});
            printHelp(help.popup);
            return null;
        }
        i += 1;
    }

    if (result.text_arg.len == 0) {
        printHelp(help.popup);
        return null;
    }

    return result;
}

// ---------------------------------------------------------------------------
// List
// ---------------------------------------------------------------------------

pub fn parseList(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len) {
        // Bare `attyx list` — show full tree
        return .{ .command = .list, .target_pid = target_pid, .json_output = json_output };
    }
    const sub = args[start + 1];
    if (isHelp(sub)) showHelp(help.list);
    if (std.mem.eql(u8, sub, "sessions")) {
        return .{ .command = .session_list, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, sub, "tabs")) {
        return .{ .command = .list_tabs, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, sub, "splits") or std.mem.eql(u8, sub, "panes")) {
        return .{ .command = .list_splits, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, sub, "agents")) {
        // Optional --pane/-p <id> restricts the list to one agent's pane.
        var result = IpcRequest{ .command = .list_agents, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "--pane") or std.mem.eql(u8, args[i], "-p")) {
                if (i + 1 >= args.len) fatal("--pane requires a pane ID");
                i += 1;
                parsePaneArg(args[i], &result);
            }
            i += 1;
        }
        return result;
    }
    std.debug.print("error: unknown list target '{s}'\n\n", .{sub});
    printHelp(help.list);
    return null;
}

// ---------------------------------------------------------------------------
// Watch
// ---------------------------------------------------------------------------

pub fn parseWatch(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.watch);
        printHelp(help.watch);
        return null;
    }
    const target = args[start + 1];
    if (std.mem.eql(u8, target, "agents")) {
        // Optional --pane/-p <id> restricts the stream to one agent's pane.
        var result = IpcRequest{ .command = .watch_agents, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "--pane") or std.mem.eql(u8, args[i], "-p")) {
                if (i + 1 >= args.len) fatal("--pane requires a pane ID");
                i += 1;
                parsePaneArg(args[i], &result);
            }
            i += 1;
        }
        return result;
    }
    std.debug.print("error: unknown watch target '{s}'\n\n", .{target});
    printHelp(help.watch);
    return null;
}

// ---------------------------------------------------------------------------
// Session
// ---------------------------------------------------------------------------

pub fn parseAgent(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.agent);
        printHelp(help.agent);
        return null;
    }
    const action = args[start + 1];
    if (std.mem.eql(u8, action, "send")) {
        if (hasHelp(args, start + 1)) showHelp(help.agent);
        var r = IpcRequest{ .command = .agent_send, .target_pid = target_pid, .json_output = json_output };
        var prompt: []const u8 = "";
        var i = start + 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--pane") or std.mem.eql(u8, arg, "-p")) {
                if (i + 1 >= args.len) fatal("--pane requires a pane ID");
                i += 1;
                parsePaneArg(args[i], &r);
            } else if (std.mem.eql(u8, arg, "--wait")) {
                r.wait = true;
            } else if (std.mem.eql(u8, arg, "--capture")) {
                r.agent_capture = true;
            } else if (std.mem.eql(u8, arg, "--tokens")) {
                r.agent_tokens = true;
            } else if (std.mem.eql(u8, arg, "--timeout")) {
                if (i + 1 >= args.len) fatal("--timeout requires seconds");
                i += 1;
                r.agent_timeout_s = std.fmt.parseInt(u32, args[i], 10) catch fatal("--timeout: invalid seconds");
            } else if (std.mem.eql(u8, arg, "--submit-key")) {
                if (i + 1 >= args.len) fatal("--submit-key requires a key");
                i += 1;
                r.agent_submit_key = args[i];
            } else if (prompt.len == 0) {
                prompt = args[i];
            }
        }
        if (r.pane_id == 0) fatal("agent send requires --pane <id>");
        if (prompt.len == 0) {
            printHelp(help.agent);
            return null;
        }
        // --capture / --tokens only make sense once the turn completes.
        if (r.agent_capture or r.agent_tokens) r.wait = true;
        r.text_arg = prompt;
        return r;
    } else if (std.mem.eql(u8, action, "await")) {
        if (hasHelp(args, start + 1)) showHelp(help.agent);
        var r = IpcRequest{ .command = .agent_await, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--pane") or std.mem.eql(u8, arg, "-p")) {
                if (i + 1 >= args.len) fatal("--pane requires a pane ID");
                i += 1;
                parsePaneArg(args[i], &r);
            } else if (std.mem.eql(u8, arg, "--state")) {
                if (i + 1 >= args.len) fatal("--state requires idle|input|any");
                i += 1;
                const v = args[i];
                r.agent_await_state = if (std.mem.eql(u8, v, "idle")) .idle else if (std.mem.eql(u8, v, "input")) .input else if (std.mem.eql(u8, v, "any")) .any else fatal("--state must be idle, input, or any");
            } else if (std.mem.eql(u8, arg, "--timeout")) {
                if (i + 1 >= args.len) fatal("--timeout requires seconds");
                i += 1;
                r.agent_timeout_s = std.fmt.parseInt(u32, args[i], 10) catch fatal("--timeout: invalid seconds");
            }
        }
        if (r.pane_id == 0) fatal("agent await requires --pane <id>");
        return r;
    } else if (std.mem.eql(u8, action, "read")) {
        if (hasHelp(args, start + 1)) showHelp(help.agent);
        var r = IpcRequest{ .command = .agent_read, .target_pid = target_pid, .json_output = json_output };
        var i = start + 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--pane") or std.mem.eql(u8, arg, "-p")) {
                if (i + 1 >= args.len) fatal("--pane requires a pane ID");
                i += 1;
                parsePaneArg(args[i], &r);
            } else if (std.mem.eql(u8, arg, "--offset") or std.mem.eql(u8, arg, "-o")) {
                if (i + 1 >= args.len) fatal("--offset requires a number");
                i += 1;
                r.agent_offset = std.fmt.parseInt(u32, args[i], 10) catch fatal("--offset: invalid number");
            } else if (std.mem.eql(u8, arg, "--count") or std.mem.eql(u8, arg, "-c")) {
                if (i + 1 >= args.len) fatal("--count requires a number");
                i += 1;
                r.agent_count = std.fmt.parseInt(u32, args[i], 10) catch fatal("--count: invalid number");
                if (r.agent_count == 0) fatal("--count must be at least 1");
            }
        }
        if (r.pane_id == 0) fatal("agent read requires --pane <id>");
        return r;
    }
    printHelp(help.agent);
    return null;
}

pub fn parseSession(args: []const [:0]const u8, start: usize, target_pid: ?u32, json_output: bool) ?IpcRequest {
    if (start + 1 >= args.len or isHelp(args[start + 1])) {
        if (start + 1 < args.len and isHelp(args[start + 1])) showHelp(help.session);
        printHelp(help.session);
        return null;
    }
    const action = args[start + 1];
    if (std.mem.eql(u8, action, "list")) {
        return .{ .command = .session_list, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "create")) {
        if (hasHelp(args, start + 1)) showHelp(help.session_create);
        var bg = false;
        var pos1: []const u8 = "";
        var pos2: []const u8 = "";
        var i = start + 2;
        while (i < args.len) {
            if (std.mem.eql(u8, args[i], "-b") or std.mem.eql(u8, args[i], "--background")) {
                bg = true;
            } else if (pos1.len == 0) {
                pos1 = args[i];
            } else if (pos2.len == 0) {
                pos2 = args[i];
            }
            i += 1;
        }
        // Disambiguate cwd vs session name.
        // Two positionals: pos1 is always cwd, pos2 is name (validate cwd).
        // One positional: only treat as cwd if it looks like a path (contains
        // '/', starts with '.' or '~') AND is an existing directory. Plain
        // words like "myproject" are always treated as a session name, even
        // if a same-named directory happens to exist in the cwd.
        var cwd: []const u8 = "";
        var name: []const u8 = "";
        if (pos1.len > 0) {
            if (pos2.len > 0) {
                if (!isDirectory(pos1)) fatal("first positional must be an existing directory when two arguments are given");
                cwd = pos1;
                name = pos2;
            } else if (looksLikePath(pos1) and isDirectory(pos1)) {
                cwd = pos1;
            } else {
                name = pos1;
            }
        }
        return .{ .command = .session_create, .text_arg = name, .cwd_arg = cwd, .background = bg, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "kill")) {
        if (hasHelp(args, start + 1)) showHelp(help.session_kill);
        if (start + 2 >= args.len) {
            printHelp(help.session_kill);
            return null;
        }
        const id = std.fmt.parseInt(u32, args[start + 2], 10) catch fatal("invalid session id");
        return .{ .command = .session_kill, .session_id_arg = id, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "switch")) {
        if (hasHelp(args, start + 1)) showHelp(help.session_switch);
        if (start + 2 >= args.len) {
            printHelp(help.session_switch);
            return null;
        }
        const id = std.fmt.parseInt(u32, args[start + 2], 10) catch fatal("invalid session id");
        return .{ .command = .session_switch, .session_id_arg = id, .target_pid = target_pid, .json_output = json_output };
    } else if (std.mem.eql(u8, action, "rename")) {
        if (hasHelp(args, start + 1)) showHelp(help.session_rename);
        if (start + 2 >= args.len) {
            printHelp(help.session_rename);
            return null;
        }
        // Try `session rename <id> <name>` first, fall back to `session rename <name>` (current session)
        if (start + 3 < args.len) {
            if (std.fmt.parseInt(u32, args[start + 2], 10)) |id| {
                return .{ .command = .session_rename, .session_id_arg = id, .text_arg = args[start + 3], .target_pid = target_pid, .json_output = json_output };
            } else |_| {}
        }
        // No id or parse failed — rename current session
        return .{ .command = .session_rename, .session_id_arg = 0, .text_arg = args[start + 2], .target_pid = target_pid, .json_output = json_output };
    }
    std.debug.print("error: unknown session command '{s}'\n\n", .{action});
    printHelp(help.session);
    return null;
}
