const std = @import("std");
const builtin = @import("builtin");
const attyx = @import("attyx");
const cli = @import("config/cli.zig");
const config_mod = @import("config/config.zig");
const logging = @import("logging/log.zig");
const cli_commands = @import("cli_commands");
const session_connect = @import("app/session_connect.zig");
const agent_integration = @import("app/agent_integration.zig");
const dashboard_run = @import("ipc/dashboard/run.zig");

const is_windows = builtin.os.tag == .windows;

fn debugToFile(msg: []const u8) void {
    var path_buf: [256]u8 = undefined;
    const path = session_connect.statePath(&path_buf, "daemon-debug{s}.log") orelse return;
    const file = std.fs.createFileAbsolute(path, .{ .truncate = false }) catch return;
    defer file.close();
    file.seekFromEnd(0) catch {};
    file.writeAll(msg) catch {};
    file.writeAll("\n") catch {};
}

// These modules are deeply POSIX (Unix sockets, signals, poll, fork/exec).
// On Windows they'll need complete rewrites (Phase 1+), so avoid importing
// them at all to prevent type-checking failures on POSIX-only types.
const terminal = if (!is_windows) @import("app/terminal.zig") else @import("app/terminal_windows.zig");
// On Windows, terminal.zig is not imported (deeply POSIX), so bridge
// symbols it normally exports are missing. Pull them from stubs instead.
comptime {
    if (is_windows) _ = @import("app/windows_stubs.zig");
}
const daemon = if (!is_windows) @import("app/daemon/daemon.zig") else @import("app/daemon/daemon_windows.zig");
const host_process = if (is_windows) @import("app/daemon/host_process.zig") else struct {};
const ipc_client = @import("ipc/client.zig");

const base_url: []const u8 = if (std.mem.eql(u8, attyx.env, "production"))
    "https://app.semos.sh"
else
    "http://localhost:8085";

pub const std_options: std.Options = .{
    .logFn = logging.stdLogFn,
};

// Daemon panic handler — routes panics to the debug log file since the
// daemon process has no console (DETACHED_PROCESS).
var g_daemon_panic_handler_installed: bool = false;

fn installDaemonPanicHandler() void {
    g_daemon_panic_handler_installed = true;
}

/// Custom panic: on Windows daemon, log to file; otherwise use default.
pub const panic = std.debug.FullPanic(panicImpl);

fn panicImpl(msg: []const u8, ret_addr: ?usize) noreturn {
    if (is_windows) {
        // Static buffer — must not use stack (might be blown).
        const S = struct {
            var buf: [512]u8 = undefined;
            var path_buf: [256]u8 = undefined;
        };
        const text = if (ret_addr) |addr|
            std.fmt.bufPrint(&S.buf, "PANIC at 0x{x}: {s}", .{ addr, msg }) catch msg
        else
            std.fmt.bufPrint(&S.buf, "PANIC: {s}", .{msg}) catch msg;
        // Write directly — debugToFile also has stack locals
        const path = session_connect.statePath(&S.path_buf, "daemon-debug{s}.log") orelse {
            std.process.exit(3);
        };
        const file = std.fs.createFileAbsolute(path, .{ .truncate = false }) catch {
            std.process.exit(3);
        };
        file.seekFromEnd(0) catch {};
        file.writeAll(text) catch {};
        file.writeAll("\n") catch {};
        file.close();
        std.process.exit(3);
    }
    std.debug.defaultPanic(msg, ret_addr);
}

// Windows SEH crash handler — catches C-level crashes that bypass Zig's panic.
const seh = if (is_windows) struct {
    const EXCEPTION_POINTERS = extern struct {
        ExceptionRecord: *extern struct {
            ExceptionCode: u32,
            ExceptionFlags: u32,
            ExceptionRecord: ?*anyopaque,
            ExceptionAddress: ?*anyopaque,
        },
        ContextRecord: ?*anyopaque,
    };
    extern "kernel32" fn SetUnhandledExceptionFilter(
        lpTopLevelExceptionFilter: ?*const fn (*EXCEPTION_POINTERS) callconv(.winapi) i32,
    ) callconv(.winapi) ?*anyopaque;

    fn crashHandler(info: *EXCEPTION_POINTERS) callconv(.winapi) i32 {
        const S = struct {
            var buf: [512]u8 = undefined;
            var path_buf: [256]u8 = undefined;
        };
        const code = info.ExceptionRecord.ExceptionCode;
        const addr = @intFromPtr(info.ExceptionRecord.ExceptionAddress);
        const text = std.fmt.bufPrint(&S.buf, "CRASH: exception 0x{x:0>8} at 0x{x}", .{ code, addr }) catch "CRASH: unknown";
        const path = session_connect.statePath(&S.path_buf, "daemon-debug{s}.log") orelse return 0;
        const file = std.fs.createFileAbsolute(path, .{ .truncate = false }) catch return 0;
        file.seekFromEnd(0) catch {};
        file.writeAll(text) catch {};
        file.writeAll("\n") catch {};
        file.close();
        return 0; // EXCEPTION_CONTINUE_SEARCH — let Windows handle it
    }

    fn install() void {
        _ = SetUnhandledExceptionFilter(&crashHandler);
    }
} else struct {
    fn install() void {}
};

// Windows API imports for console management and error dialogs.
const win32 = if (is_windows) struct {
    const ATTACH_PARENT_PROCESS: u32 = 0xFFFFFFFF;
    extern "kernel32" fn AttachConsole(dwProcessId: u32) callconv(.c) i32;
    extern "kernel32" fn AllocConsole() callconv(.c) i32;
    extern "kernel32" fn FreeConsole() callconv(.c) i32;
    extern "user32" fn MessageBoxA(
        hWnd: ?*anyopaque,
        lpText: [*:0]const u8,
        lpCaption: [*:0]const u8,
        uType: u32,
    ) callconv(.c) i32;
} else struct {};

/// Show a Windows MessageBox for fatal errors (GUI path has no console).
fn winFatal(msg: []const u8) noreturn {
    if (is_windows) {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s}\x00", .{msg}) catch "Fatal error\x00";
        _ = win32.MessageBoxA(null, text[0 .. text.len - 1 :0], "Attyx Error", 0x10);
    }
    std.process.exit(1);
}

pub fn main() !void {
    // Install SEH crash handler first — catches C-level crashes.
    seh.install();

    if (is_windows) {
        _ = win32.AttachConsole(win32.ATTACH_PARENT_PROCESS);
    }

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};

    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (!is_windows and args.len == 2) {
        if (std.process.getEnvVarOwned(allocator, "ATTYX_REX_ASKPASS_SOCKET")) |socket| {
            defer allocator.free(socket);
            const kind = std.process.getEnvVarOwned(allocator, "SSH_ASKPASS_PROMPT") catch null;
            defer if (kind) |value| allocator.free(value);
            attyx.rex_host.authentication.helper(socket, args[1], if (kind) |v| std.mem.eql(u8, v, "confirm") else false) catch std.process.exit(1);
            return;
        } else |_| {}
    }

    // Askpass never initializes application state.
    session_connect.migrateToStateDir();
    const result = cli.parse(args);

    switch (result.action) {
        .show_help => {
            cli.printUsage();
            return;
        },
        .login => {
            cli_commands.doLogin(allocator, base_url) catch |err| {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "error: login failed: {s}\n", .{@errorName(err)}) catch "error: login failed\n";
                std.fs.File.stderr().writeAll(msg) catch {};
                std.process.exit(1);
            };
            return;
        },
        .device => {
            cli_commands.doDevice(allocator, base_url) catch |err| {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "error: {s}\n", .{@errorName(err)}) catch "error: failed to get device info\n";
                std.fs.File.stderr().writeAll(msg) catch {};
                std.process.exit(1);
            };
            return;
        },
        .uninstall => {
            cli_commands.doUninstall();
            return;
        },
        .skill => {
            cli_commands.doSkill(args);
            return;
        },
        .daemon => {
            // Daemon must not be attached to any console — if main()
            // attached to the parent's console above, detach now.
            // Otherwise CTRL_CLOSE_EVENT kills the daemon when the
            // console owner exits.
            if (is_windows) _ = win32.FreeConsole();
            if (is_windows) installDaemonPanicHandler();
            daemon.run(allocator, null) catch |err| {
                var ebuf: [256]u8 = undefined;
                const emsg = std.fmt.bufPrint(&ebuf, "daemon failed: {s}", .{@errorName(err)}) catch "daemon failed";
                debugToFile(emsg);
                std.process.exit(1);
            };
            return;
        },
        .daemon_restore => {
            if (is_windows) _ = win32.FreeConsole();
            // Extract restore path from args: attyx daemon --restore <path>
            const restore_path: ?[]const u8 = if (args.len > 3) args[3] else null;
            daemon.run(allocator, restore_path) catch |err| {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "error: daemon restore failed: {s}\n", .{@errorName(err)}) catch "error: daemon restore failed\n";
                std.fs.File.stderr().writeAll(msg) catch {};
                std.process.exit(1);
            };
            return;
        },
        .host => {
            if (is_windows) {
                // Don't FreeConsole — host is spawned with CREATE_NO_WINDOW
                // which provides a hidden console. Freeing it would force
                // ensureHiddenConsole() to AllocConsole (visible flash).
                host_process.run(allocator, args) catch |err| {
                    var buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "host process failed: {s}", .{@errorName(err)}) catch "host process failed";
                    debugToFile(msg);
                    std.process.exit(1);
                };
            }
            return;
        },
        .kill_daemon => {
            cli_commands.doKillDaemon();
            return;
        },
        .restart_daemon => {
            cli_commands.doRestartDaemon();
            return;
        },
        .ipc_command => {
            ipc_client.run(args);
            return;
        },
        .mcp => {
            @import("ipc/mcp.zig").run(allocator);
            return;
        },
        .dashboard => {
            var once = false;
            for (args) |a| {
                if (std.mem.eql(u8, a, "--once")) once = true;
            }
            dashboard_run.run(allocator, .{ .once = once });
            return;
        },
        .print_config => {
            var merged = try loadMergedConfig(allocator, result.no_config, result.config_path, args);
            defer merged.deinit();
            const output = merged.formatConfig(allocator) catch {
                fatal("failed to format config");
            };
            defer allocator.free(output);
            std.fs.File.stdout().writeAll(output) catch {};
            return;
        },
        .run => {},
    }

    // GUI path — detach from any inherited console (we don't need it).
    if (is_windows) {
        _ = win32.FreeConsole();
    }

    // Silently update installed skills (e.g. Claude Code /attyx) to match this build
    cli_commands.autoUpdateSkills();

    var merged = loadMergedConfig(allocator, result.no_config, result.config_path, args) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Failed to load config: {s}", .{@errorName(err)}) catch "Failed to load config";
        winFatal(msg);
    };
    defer merged.deinit();

    const log_level = if (merged.log_level) |s|
        logging.Level.fromString(s) orelse blk: {
            std.debug.print("warning: unknown log level '{s}', using 'info'\n", .{s});
            break :blk logging.Level.info;
        }
    else
        logging.Level.info;
    logging.init(log_level, merged.log_file);
    defer logging.deinit();

    // Install AI-agent status hooks (Claude Code) once, before any pane runs.
    // Self-gated: the emitter only fires inside attyx (ATTYX_PID set).
    if (!is_windows and merged.agent_status) {
        agent_integration.install(allocator, std.posix.getenv("HOME") orelse "", merged.agent_telemetry);
    }

    terminal.run(merged, result.no_config, result.config_path, args, result.headless) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Terminal failed: {s}", .{@errorName(err)}) catch "Terminal failed";
        winFatal(msg);
    };
}

/// Load config with correct precedence: Defaults < ConfigFile < CLI.
fn loadMergedConfig(
    allocator: std.mem.Allocator,
    no_config: bool,
    config_path: ?[]const u8,
    args: []const [:0]const u8,
) !config_mod.AppConfig {
    var file_config = config_mod.AppConfig{};
    if (!no_config) {
        if (config_path) |path| {
            config_mod.loadFromFile(allocator, path, &file_config) catch |err| {
                if (err == error.ConfigParseError or err == error.ConfigValidationError)
                    std.process.exit(1);
                return err;
            };
        } else {
            config_mod.loadFromDefaultPath(allocator, &file_config) catch |err| {
                if (err == error.ConfigParseError or err == error.ConfigValidationError)
                    std.process.exit(1);
                return err;
            };
        }
    }
    cli.applyCliOverrides(args, &file_config);
    return file_config;
}

fn fatal(msg: []const u8) noreturn {
    std.debug.print("error: {s}\n", .{msg});
    std.process.exit(1);
}

test {
    if (!is_windows) {
        _ = @import("app/terminal.zig");
    }
    if (is_windows) {
        _ = @import("app/pty_windows.zig");
    }
    _ = @import("config/config.zig");
    _ = @import("config/cli_ipc.zig");
    _ = @import("ipc/client.zig");
    _ = @import("ipc/client_agent.zig");
    _ = @import("ipc/client_agent_machine.zig");
    _ = @import("ipc/client_agent_read.zig");
    _ = @import("ipc/mcp.zig");
    _ = @import("ipc/image_paste.zig");
    if (!is_windows) _ = @import("ipc/mcp_http.zig");
    if (!is_windows) {
        _ = @import("app/daemon/session_test.zig");
        // resize.zig forms an import cycle with event_loop.zig, which keeps its
        // in-file `test {}` from being collected; aggregate it here instead.
        _ = @import("app/ui/resize_test.zig");
        _ = @import("app/agent_integration.zig");
        _ = @import("app/agent_integration_codex.zig");
        _ = @import("app/agent_integration_opencode.zig");
        _ = @import("app/shell_scripts_posix.zig");
        // Dashboard TUI (posix-only). Pure modules carry the tests.
        _ = @import("ipc/dashboard/model.zig");
        _ = @import("ipc/dashboard/format.zig");
        _ = @import("ipc/dashboard/input.zig");
        _ = @import("ipc/dashboard/render.zig");
    }
}

test "AttyxCell struct layout matches C" {
    // bridge.h requires the platform C layer — skip on Windows where it doesn't exist yet.
    if (comptime is_windows) return;
    const c = @cImport(@cInclude("bridge.h"));
    try @import("std").testing.expectEqual(@as(usize, 24), @sizeOf(c.AttyxCell));
    try @import("std").testing.expectEqual(@as(usize, 20), @offsetOf(c.AttyxCell, "link_id"));
}
