const std = @import("std");
const rpc = @import("client.zig");
const model = @import("layout.zig");

pub const Request = struct {
    op: enum { create, rename, delete, move_window },
    session: ?model.Block = null,
    destination: ?model.Block = null,
    tab: u8 = 0,
    label: [128]u8 = undefined,
    label_len: u8 = 0,

    pub fn init(op: @FieldType(Request, "op"), session: ?[]const u8, label: []const u8) !Request {
        if (label.len > 128 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidRexLabel;
        for (label) |b| if (b < 32 or b == 127) return error.InvalidRexLabel;
        var result = Request{ .op = op, .session = if (session) |id| try model.Block.init(id) else null, .label_len = @intCast(label.len) };
        if (op != .create and result.session == null) return error.InvalidRexSession;
        @memcpy(result.label[0..label.len], label);
        return result;
    }
};

pub fn perform(client: *rpc.Client, view: *const model.View, request: Request) !?model.Block {
    const session = if (request.session) |*id| id.name() else "";
    var reply = switch (request.op) {
        .create => try client.call("session.create", .{ .label = request.label[0..request.label_len], .initial_windows = .{.{ .layout = .{ .block = .{ .flavor = "com.superlogical.terminal.shell" } } }} }),
        .rename => try client.call("session.set_label", .{ .session_id = session, .label = request.label[0..request.label_len] }),
        .delete => try client.call("session.destroy", .{ .session_id = session }),
        .move_window => blk: {
            if (request.tab >= view.layout.tab_count or request.destination == null) return error.InvalidRexTab;
            break :blk try client.call("session.transfer_window", .{ .session_id = session, .window_id = view.windows[request.tab].name(), .to_session_id = request.destination.?.name(), .focus = true });
        },
    };
    defer reply.deinit();
    return if (request.op == .create) try model.Block.init(try rpc.string(try rpc.field(reply.value, "payload"), "session_id")) else null;
}

test "Rex session operation validates names and required identities" {
    const request = try Request.init(.rename, "session:work", "work é");
    try std.testing.expectEqualStrings("work é", request.label[0..request.label_len]);
    try std.testing.expectError(error.InvalidRexSession, Request.init(.delete, null, ""));
    try std.testing.expectError(error.InvalidRexLabel, Request.init(.create, null, "bad\nname"));
    try std.testing.expectError(error.InvalidRexLabel, Request.init(.create, null, "x" ** 129));
}
