const std = @import("std");
const rpc = @import("client.zig");
const ws = @import("websocket.zig");

pub fn reference(random: [16]u8) [43]u8 {
    var uuid = random;
    uuid[6] = (uuid[6] & 15) | 0x40;
    uuid[8] = (uuid[8] & 63) | 0x80;
    const hex = std.fmt.bytesToHex(uuid, .lower);
    var result: [43]u8 = undefined;
    _ = std.fmt.bufPrint(&result, "upload:{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) catch unreachable;
    return result;
}

pub fn send(client: *rpc.Client, socket: []const u8, session: []const u8, block: []const u8, path: []const u8) !void {
    var file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    const info = try file.stat();
    if (info.kind != .file) return error.RexUploadNotRegularFile;
    if (info.size > 64 * 1024 * 1024) return error.RexUploadTooLarge;
    var random: [16]u8 = undefined;
    std.crypto.random.bytes(&random);
    const ref = reference(random);
    var reply = try client.blockCall(session, block, "com.superlogical.terminal.upload_begin", .{ .ref = ref[0..], .name = std.fs.path.basename(path), .size = info.size });
    defer reply.deinit();
    const ticket = try rpc.string(try rpc.field(reply.value, "payload"), "ticket");
    if (ticket.len != 22) return error.InvalidRexMessage;
    var hello: [17]u8 = undefined;
    hello[0] = 1;
    try std.base64.url_safe_no_pad.Decoder.decode(hello[1..], ticket);
    var connection = try ws.Connection.open(client.connection.allocator, socket, "/api/data", "rex.data.bytes.v1");
    defer connection.close();
    try connection.send(2, &hello);
    const welcome = try connection.receive();
    defer connection.allocator.free(welcome.bytes);
    if (welcome.opcode != 2 or welcome.bytes.len != 32 or welcome.bytes[0] != 0x81 or std.mem.readInt(u64, welcome.bytes[24..32], .little) == 0) return error.RexDataRejected;
    var buffer: [65536]u8 = undefined;
    var sent: u64 = 0;
    while (sent < info.size) {
        const n = try file.read(buffer[0..@min(buffer.len, info.size - sent)]);
        if (n == 0) return error.RexUploadFileChanged;
        try connection.send(2, buffer[0..n]);
        sent += n;
    }
    if (try file.read(buffer[0..1]) != 0) return error.RexUploadFileChanged;
    try connection.send(2, "");
    while (true) {
        const message = connection.receive() catch |err| {
            if (err == error.RexDisconnected and connection.close_code == 1000) return;
            return error.RexUploadFailed;
        };
        connection.allocator.free(message.bytes);
    }
}

test "Rex upload references use canonical random UUIDv4" {
    const id = reference(.{0} ** 16);
    try std.testing.expectEqualStrings("upload:00000000-0000-4000-8000-000000000000", &id);
}
