//! Restore snapshot graphics into Attyx's native image stores.
const std = @import("std");
const Reader = @import("reader.zig").Reader;
const Page = @import("snapshot_page.zig").Page;
const native = @import("../term/graphics_store.zig");
const Command = @import("../term/graphics_cmd.zig").GraphicsCommand;

const Image = struct {
    key: u16,
    id: u32,
    width: u32,
    height: u32,
    format: u8,
    lengths: [64]u64 = .{0} ** 64,
    frames: u8 = 1,
    current: u8 = 0,
    seen: u64 = 0,
};
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    stores: [2]?*native.GraphicsStore = .{ null, null },
    images: std.ArrayListUnmanaged(Image) = .{},
    bytes: usize = 0,

    pub fn deinit(self: *Decoder) void {
        for (self.stores) |store| if (store) |s| {
            s.deinit();
            self.allocator.destroy(s);
        };
        self.images.deinit(self.allocator);
    }

    pub fn storage(self: *Decoder, bytes: []const u8, pages: []const Page, screen_rows: usize) !void {
        var r = Reader{ .bytes = bytes };
        const key = try r.int(u16);
        if (key > 1 or self.stores[key] != null) return error.InvalidSnapshot;
        const store = try self.allocator.create(native.GraphicsStore);
        store.* = native.GraphicsStore.init(self.allocator);
        self.stores[key] = store;
        store.next_id = try r.int(u32);
        _ = try r.int(u32);
        const images = try r.int(u32);
        const placements = try r.int(u32);
        const loading = try r.int(u8);
        if (images > 512 or placements > 256 or loading > 1) return error.SnapshotTooLarge;
        for (0..images) |_| {
            var img = Image{ .key = key, .id = try r.int(u32), .width = 0, .height = 0, .format = 0 };
            for (self.images.items) |other| if (other.key == key and other.id == img.id) return error.InvalidSnapshot;
            _ = try r.int(u32);
            img.width = try r.int(u32);
            img.height = try r.int(u32);
            img.format = try r.int(u8);
            _ = try r.int(u8);
            img.lengths[0] = try r.int(u64);
            const channels: u64 = switch (img.format) {
                0 => 3,
                1 => 4,
                3 => 2,
                4 => 1,
                else => return error.InvalidSnapshot,
            };
            if (img.width == 0 or img.height == 0 or img.width > 16384 or img.height > 16384 or img.lengths[0] != @as(u64, img.width) * img.height * channels) return error.InvalidSnapshot;
            const animation = try r.int(u8);
            if (animation > 1) return error.InvalidSnapshot;
            if (animation == 1) {
                // shortcut: restore the current frame; animate when Attyx supports animation.
                _ = try r.take(9);
                const current = try r.int(u32);
                _ = try r.int(u32);
                const frames = try r.int(u32);
                if (frames >= 64 or current > frames) return error.SnapshotTooLarge;
                img.frames = @intCast(frames + 1);
                img.current = @intCast(current);
                for (1..img.frames) |i| {
                    _ = try r.int(u32);
                    img.lengths[i] = try r.int(u64);
                    if (img.lengths[i] != @as(u64, img.width) * img.height * 4) return error.InvalidSnapshot;
                }
            }
            const expanded = @as(usize, img.width) * img.height * 4;
            if (expanded > 64 * 1024 * 1024 - self.bytes) return error.SnapshotTooLarge;
            self.bytes += expanded;
            try self.images.append(self.allocator, img);
        }
        for (0..placements) |_| try self.placement(&r, store, pages, screen_rows, null);
        if (loading == 1) try self.load(&r, store);
        try r.end();
    }

    fn placement(self: *Decoder, r: *Reader, store: *native.GraphicsStore, pages: []const Page, screen_rows: usize, history_row: ?i32) !void {
        _ = self;
        var p = native.Placement{ .image_id = try r.int(u32) };
        const tag = try r.int(u8);
        if (tag > 1) return error.InvalidSnapshot;
        p.placement_id = try r.int(u32);
        switch (try r.int(u8)) {
            0 => {
                const page = if (history_row != null) 0 else try r.int(u16);
                const y = try r.int(u16);
                const x = try r.int(u16);
                if (page >= pages.len or y >= pages[page].wrapped.len or x >= pages[page].cols) return error.InvalidSnapshot;
                var total: i32 = 0;
                var before: i32 = 0;
                for (pages, 0..) |pg, i| {
                    total += @intCast(pg.wrapped.len);
                    if (i < page) before += @intCast(pg.wrapped.len);
                }
                p.row = (history_row orelse (@as(i32, @intCast(screen_rows)) - total + before)) + y;
                p.col = x;
            },
            1 => p.virtual = true,
            2 => {
                const parent_image = try r.int(u32);
                _ = try r.int(u8);
                const parent_id = try r.int(u32);
                const dx = try r.int(i32);
                const dy = try r.int(i32);
                var found = false;
                for (store.placements.items) |parent| if (parent.image_id == parent_image and parent.placement_id == parent_id) {
                    p.col = std.math.add(i32, parent.col, dx) catch return error.InvalidSnapshot;
                    p.row = std.math.add(i32, parent.row, dy) catch return error.InvalidSnapshot;
                    found = true;
                    break;
                };
                if (!found) return error.InvalidSnapshot;
            },
            else => return error.InvalidSnapshot,
        }
        p.cell_x_off = try r.int(u32);
        p.cell_y_off = try r.int(u32);
        p.src_x = try r.int(u32);
        p.src_y = try r.int(u32);
        p.src_width = try r.int(u32);
        p.src_height = try r.int(u32);
        p.display_cols = try r.int(u32);
        p.display_rows = try r.int(u32);
        p.z_index = try r.int(i32);
        if (store.placements.items.len == 256) return error.SnapshotTooLarge;
        try store.addPlacement(p);
    }

    pub fn history(self: *Decoder, bytes: []const u8, page: Page, row: i32) !void {
        var r = Reader{ .bytes = bytes };
        const key = try r.int(u16);
        if (key > 1) return error.InvalidSnapshot;
        const store = self.stores[key] orelse return error.InvalidSnapshot;
        const count = try r.int(u32);
        if (count > 256) return error.SnapshotTooLarge;
        for (0..count) |_| try self.placement(&r, store, &.{page}, 0, row);
        try r.end();
    }

    pub fn payload(self: *Decoder, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const key = try r.int(u16);
        const id = try r.int(u32);
        const frame = try r.int(u32);
        const length = try r.int(u64);
        const data = try r.take(std.math.cast(usize, length) orelse return error.SnapshotTooLarge);
        try r.end();
        for (self.images.items) |*img| if (img.key == key and img.id == id) {
            if (frame < 1 or frame > img.frames or length != img.lengths[frame - 1]) return error.InvalidSnapshot;
            const bit = @as(u64, 1) << @as(u6, @intCast(frame - 1));
            if (img.seen & bit != 0) return error.InvalidSnapshot;
            img.seen |= bit;
            if (frame - 1 != img.current) return;
            const pixels = try self.allocator.alloc(u8, @as(usize, img.width) * img.height * 4);
            errdefer self.allocator.free(pixels);
            const format = if (frame > 1) 1 else img.format;
            for (0..pixels.len / 4) |i| {
                const out = pixels[i * 4 ..][0..4];
                switch (format) {
                    0 => {
                        @memcpy(out[0..3], data[i * 3 ..][0..3]);
                        out[3] = 255;
                    },
                    1 => @memcpy(out, data[i * 4 ..][0..4]),
                    3 => {
                        @memset(out[0..3], data[i * 2]);
                        out[3] = data[i * 2 + 1];
                    },
                    4 => {
                        @memset(out[0..3], data[i]);
                        out[3] = 255;
                    },
                    else => unreachable,
                }
            }
            try self.stores[key].?.putImage(.{ .id = id, .width = img.width, .height = img.height, .pixels = pixels });
            return;
        };
        return error.InvalidSnapshot;
    }

    fn load(self: *Decoder, r: *Reader, store: *native.GraphicsStore) !void {
        var cmd = Command{ .action = .transmit, .image_id = try r.int(u32) };
        cmd.image_number = try r.int(u32);
        cmd.src_width = try r.int(u32);
        cmd.src_height = try r.int(u32);
        cmd.format = switch (try r.int(u8)) {
            0 => .rgb24,
            1 => .rgba32,
            2 => .png,
            else => return error.InvalidSnapshot,
        };
        cmd.compression = switch (try r.int(u8)) {
            0 => .none,
            1 => .zlib,
            else => return error.InvalidSnapshot,
        };
        _ = try r.int(u8);
        cmd.quiet = try r.int(u8);
        _ = try r.take(16);
        const display = try r.int(u8);
        if (display > 1) return error.InvalidSnapshot;
        if (display == 1) {
            cmd.action = .transmit_and_display;
            const d = try r.take(66);
            cmd.placement_id = std.mem.readInt(u32, d[8..12], .little);
            cmd.src_x = std.mem.readInt(u32, d[12..16], .little);
            cmd.src_y = std.mem.readInt(u32, d[16..20], .little);
            cmd.display_width = std.mem.readInt(u32, d[20..24], .little);
            cmd.display_height = std.mem.readInt(u32, d[24..28], .little);
            cmd.cell_x_off = std.mem.readInt(u32, d[28..32], .little);
            cmd.cell_y_off = std.mem.readInt(u32, d[32..36], .little);
            cmd.display_cols = std.mem.readInt(u32, d[36..40], .little);
            cmd.display_rows = std.mem.readInt(u32, d[40..44], .little);
            cmd.virtual = d[45] != 0;
            cmd.z_index = std.mem.readInt(i32, d[62..66], .little);
        }
        const animation = try r.int(u8);
        if (animation > 1) return error.InvalidSnapshot;
        if (animation == 1) _ = try r.take(61);
        const data = try r.string();
        const encoded = try self.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(data.len));
        defer self.allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, data);
        try store.appendChunk(encoded);
        store.chunk_cmd = cmd;
        store.chunk_image_id = cmd.image_id;
    }

    pub fn finish(self: *Decoder) !void {
        for (self.images.items) |img| {
            const expected = if (img.frames == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(img.frames))) - 1;
            if (img.seen != expected) return error.InvalidSnapshot;
        }
    }
};

test "snapshot and live Kitty placements retain pixel offsets" {
    var decoder = Decoder{ .allocator = std.testing.allocator };
    defer decoder.deinit();
    var store = native.GraphicsStore.init(std.testing.allocator);
    defer store.deinit();
    var bytes = [_]u8{0} ** 46;
    bytes[0] = 1;
    bytes[9] = 1; // virtual placement has no page reference
    std.mem.writeInt(u32, bytes[10..14], 3, .little);
    std.mem.writeInt(u32, bytes[14..18], 7, .little);
    var reader = Reader{ .bytes = &bytes };
    try decoder.placement(&reader, &store, &.{}, 0, null);
    try reader.end();
    try std.testing.expectEqual(@as(u32, 3), store.placements.items[0].cell_x_off);
    try std.testing.expectEqual(@as(u32, 7), store.placements.items[0].cell_y_off);
    var engine = try @import("../term/engine.zig").Engine.init(std.testing.allocator, 3, 4, 10);
    defer engine.deinit();
    engine.feed("\x1b_Gf=32,s=1,v=1,i=42,X=3,Y=7;/wAA/w==\x1b\\");
    const placement = engine.state.graphics_store.?.placements.items[0];
    try std.testing.expectEqual(@as(u32, 3), placement.cell_x_off);
    try std.testing.expectEqual(@as(u32, 7), placement.cell_y_off);
}
