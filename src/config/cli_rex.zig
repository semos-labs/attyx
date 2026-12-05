const std = @import("std");
const ipc = @import("cli_ipc.zig");

const help =
    \\Usage: attyx rex connect <unix:///socket|ssh://host/socket>
    \\       attyx rex list
    \\       attyx rex attach <session-id>
    \\       attyx rex detach
    \\       attyx rex create <name>
    \\       attyx rex rename <session-id> <name>
    \\       attyx rex delete <session-id>
    \\       attyx rex move <destination-session-id>
    \\       attyx rex resize <JSON: before,after,direction,ratio>
    \\       attyx rex servers
    \\       attyx rex forget <endpoint>
    \\       attyx rex server-rename <endpoint> <name>
    \\       attyx rex status
    \\       attyx rex auth -       Read {id,answer} JSON from stdin; null cancels
    \\
    \\Connect and attach return when ready. Lists and status are JSON.
    \\Once attached, use the normal tab, split, send-keys and get-text commands.
    \\SSH uses existing OpenSSH configuration, keys and trusted host keys.
;

pub fn parse(args: []const [:0]const u8) ?ipc.IpcRequest {
    if (args.len == 0 or ipc.isHelp(args[0])) {
        ipc.printHelp(help);
        return null;
    }
    if (std.mem.eql(u8, args[0], "rename") or std.mem.eql(u8, args[0], "server-rename")) {
        if (args.len != 3) return null;
        return .{ .command = if (std.mem.eql(u8, args[0], "rename")) .rex_rename else .rex_server_rename, .text_arg = args[1], .cwd_arg = args[2] };
    }
    const cmd: ipc.IpcCommand = if (std.mem.eql(u8, args[0], "servers")) .rex_servers else if (std.mem.eql(u8, args[0], "forget")) .rex_forget else if (std.mem.eql(u8, args[0], "connect")) .rex_connect else if (std.mem.eql(u8, args[0], "list")) .rex_list else if (std.mem.eql(u8, args[0], "attach")) .rex_attach else if (std.mem.eql(u8, args[0], "detach")) .rex_detach else if (std.mem.eql(u8, args[0], "status")) .rex_status else if (std.mem.eql(u8, args[0], "auth")) .rex_auth else if (std.mem.eql(u8, args[0], "create")) .rex_create else if (std.mem.eql(u8, args[0], "delete")) .rex_delete else if (std.mem.eql(u8, args[0], "move")) .rex_move else if (std.mem.eql(u8, args[0], "resize")) .rex_resize else {
        ipc.printHelp(help);
        return null;
    };
    const has_value = cmd == .rex_connect or cmd == .rex_attach or cmd == .rex_auth or cmd == .rex_create or cmd == .rex_delete or cmd == .rex_move or cmd == .rex_resize or cmd == .rex_forget;
    if (args.len != @as(usize, if (has_value) 2 else 1) or (has_value and args[1].len == 0)) {
        ipc.printHelp(help);
        return null;
    }
    if (cmd == .rex_auth and !std.mem.eql(u8, args[1], "-")) return null;
    return .{ .command = cmd, .text_arg = if (has_value) args[1] else "" };
}

test "rex CLI shares the IPC request model and global targeting" {
    const request = ipc.parse(&.{ "attyx", "rex", "connect", "ssh://build/run/rex.sock", "--target", "123" }).?;
    try std.testing.expectEqual(ipc.IpcCommand.rex_connect, request.command);
    try std.testing.expectEqual(@as(?u32, 123), request.target_pid);
    try std.testing.expectEqualStrings("ssh://build/run/rex.sock", request.text_arg);
    try std.testing.expectEqual(ipc.IpcCommand.rex_attach, parse(&.{ "attach", "session:abc" }).?.command);
    try std.testing.expectEqual(ipc.IpcCommand.rex_detach, parse(&.{"detach"}).?.command);
}
