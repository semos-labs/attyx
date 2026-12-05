const std = @import("std");
pub const max_servers = 8;
pub const Entry = struct { endpoint: []const u8, session: []const u8 = "", name: []const u8 = "" };
pub const File = struct { servers: []const Entry = &.{}, active: ?[]const u8 = null };

pub fn validate(file: File) !void {
    if (file.servers.len > max_servers) return error.TooManyRexServers;
    for (file.servers, 0..) |entry, i| {
        if (entry.endpoint.len > 256 or entry.endpoint.len == 0 or entry.session.len > 64) return error.InvalidRexServer;
        if (std.mem.startsWith(u8, entry.endpoint, "ssh://")) {
            _ = try @import("tunnel.zig").parse(entry.endpoint);
        } else if (!std.fs.path.isAbsolute(entry.endpoint) or entry.endpoint.len > 103) return error.InvalidRexServer;
        if (entry.name.len != 0) try validateName(entry.name);
        for (entry.endpoint) |b| if (b < 32 or b == 127) return error.InvalidRexServer;
        for (file.servers[0..i]) |previous| if (std.mem.eql(u8, previous.endpoint, entry.endpoint)) return error.DuplicateRexServer;
    }
    if (file.active) |active| {
        for (file.servers) |entry| if (std.mem.eql(u8, entry.endpoint, active)) return;
        return error.InvalidRexServer;
    }
}

pub fn validateName(name: []const u8) !void {
    if (name.len > 63 or std.mem.trim(u8, name, " ").len == 0 or !std.unicode.utf8ValidateSlice(name))
        return error.InvalidRexServerName;
    for (name) |b| if (b < 32 or b == 127) return error.InvalidRexServerName;
}

pub fn read(a: std.mem.Allocator, path: []const u8) !std.json.Parsed(File) {
    const bytes = try std.fs.cwd().readFileAlloc(a, path, 16384);
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(File, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    try validate(parsed.value);
    return parsed;
}

pub fn write(a: std.mem.Allocator, path: []const u8, file: File) !void {
    try validate(file);
    const bytes = try std.json.Stringify.valueAlloc(a, file, .{});
    defer a.free(bytes);
    var target = try std.fs.cwd().atomicFile(path, .{ .mode = 0o600, .write_buffer = &.{}, .make_path = true });
    defer target.deinit();
    try target.file_writer.interface.writeAll(bytes);
    try target.finish();
}

test "saved Rex servers roundtrip without credentials and reject ambiguous entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(path);
    const filename = try std.fs.path.join(std.testing.allocator, &.{ path, "rex.json" });
    defer std.testing.allocator.free(filename);
    const file = File{ .servers = &.{.{ .endpoint = "ssh://build/tmp/rex.sock", .session = "session:x", .name = "Build" }}, .active = "ssh://build/tmp/rex.sock" };
    try write(std.testing.allocator, filename, file);
    var loaded = try read(std.testing.allocator, filename);
    defer loaded.deinit();
    try std.testing.expectEqualStrings(file.active.?, loaded.value.active.?);
    try std.testing.expectEqualStrings("session:x", loaded.value.servers[0].session);
    try std.testing.expectEqualStrings("Build", loaded.value.servers[0].name);
    try std.testing.expectEqualStrings(file.servers[0].endpoint, loaded.value.servers[0].endpoint);
    try std.testing.expectError(error.DuplicateRexServer, validate(.{ .servers = &.{ file.servers[0], file.servers[0] } }));
    try std.testing.expectError(error.InvalidRexServer, validate(.{ .active = "unknown" }));
}

test "saved server names accept legacy settings and reject invalid display text" {
    var legacy = try std.json.parseFromSlice(File, std.testing.allocator,
        \\{"servers":[{"endpoint":"ssh://build/tmp/rex.sock","session":"session:x"}]}
    , .{});
    defer legacy.deinit();
    try validate(legacy.value);
    try std.testing.expectEqualStrings("", legacy.value.servers[0].name);
    try validateName("Build é");
    const limit = [_]u8{'x'} ** 64;
    try validateName(limit[0..63]);
    for ([_][]const u8{ "", "   ", "line\nfeed", "\x1b[31m", "\xff", &limit }) |bad|
        try std.testing.expectError(error.InvalidRexServerName, validateName(bad));
}
