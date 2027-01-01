const std = @import("std");
const ppm = @import("ppm.zig");
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Cursor = struct {
    bytes: Str,
    fn take(c: *Cursor, n: usize) !Str {
        if (n > c.bytes.len) return error.Truncated;
        const result = c.bytes[0..n];
        c.bytes = c.bytes[n..];
        return result;
    }
    fn byte(c: *Cursor) !u8 {
        return (try c.take(1))[0];
    }
    fn table(c: *Cursor, flags: u8) !Str {
        if (flags & 128 == 0) return "";
        return c.take(@as(usize, 6) << @intCast(flags & 7)) catch return error.ShortColorMap;
    }
    fn subblock(c: *Cursor) !Str {
        const n = c.byte() catch return error.ShortData;
        if (n > c.bytes.len) std.debug.print("ReadGIF: short data subblock\n", .{});
        return c.take(@min(n, c.bytes.len));
    }
    fn blocks(c: *Cursor, a: Alloc, dst: ?*std.ArrayList(u8)) !void {
        while (true) {
            const b = try c.subblock();
            if (b.len == 0) return;
            if (dst) |list| try list.appendSlice(a, b);
        }
    }
};
fn decode(src: Str, min: u8, out: []u8) !void {
    var decoder = try @import("lzw.zig").Decoder.init(src, min, .little, 0);
    var written: usize = 0;
    while (written < out.len) {
        const run = (try decoder.next()) orelse return error.BadCode;
        if (run.len > out.len - written) return error.BadLength;
        @memcpy(out[written..][0..run.len], run);
        written += run.len;
    }
}
const Pixels = struct {
    indexes: Str,
    table: Str,
    width: usize,
    pub fn pixel(p: Pixels, x: usize, y: usize) ![3]i32 {
        const off = @as(usize, p.indexes[y * p.width + x]) * 3;
        if (off + 3 > p.table.len) return error.BadPalette;
        return .{ p.table[off], p.table[off + 1], p.table[off + 2] };
    }
};
pub const Animation = struct {
    out: *std.Io.Writer,
    delays: std.ArrayList(i32) = .empty,
    loops: u16 = 1,
    // gif.c draws each frame directly into the window. Other callers
    // receive the composited logical GIF screen with disposal applied.
    viewer_frames: bool = false,
    fn frame(anim: *Animation, a: Alloc, canvas: mem.Image, image: mem.Image, origin: d.Point, disposal: u3, delay: i32, background: u32) !void {
        const area = d.rectaddpt(image.r, origin);
        var snapshot: ?mem.Image = null;
        defer if (snapshot) |*saved| saved.deinit();
        if (disposal == 3) {
            snapshot = try mem.Image.init(a, canvas.r, canvas.chan);
            @memcpy(snapshot.?.data, canvas.data);
        }
        try mem.memimagedraw(canvas, area, image, d.ZP, null, d.ZP, .SoverD);
        try mem.writememimage(canvas, anim.out);
        try anim.delays.append(a, delay);
        switch (disposal) {
            2 => {
                var clear = area;
                if (!d.rectclip(&clear, canvas.r)) return;
                var y = clear.min.y;
                while (y < clear.max.y) : (y += 1) {
                    var x = clear.min.x;
                    while (x < clear.max.x) : (x += 1) canvas.put(d.Pt(x, y), background);
                }
            },
            3 => @memcpy(canvas.data, snapshot.?.data),
            else => {},
        }
    }
};
pub fn animate(a: Alloc, bytes: Str, opt: ppm.Options, anim: *Animation) !void {
    _ = try parse(a, bytes, opt, "", anim);
}
pub fn read(a: Alloc, bytes: Str, opt: ppm.Options, name: ?Str) !mem.Image {
    return (try parse(a, bytes, opt, name, null)) orelse error.NoImage;
}
fn parse(a: Alloc, bytes: Str, opt: ppm.Options, name: ?Str, animation: ?*Animation) !?mem.Image {
    var c = Cursor{ .bytes = bytes };
    const hdr = try c.take(13);
    if (!std.mem.eql(u8, hdr[0..6], "GIF87a") and !std.mem.eql(u8, hdr[0..6], "GIF89a")) return error.BadSignature;
    const global = try c.table(hdr[10]);
    var transparent: ?u8 = null;
    var delay: i32 = 50;
    var disposal: u3 = 0;
    const bg = @as(usize, hdr[11]) * 3;
    const background: u32 = if (bg + 3 <= global.len) std.mem.readInt(u24, global[bg..][0..3], .big) else 0xffffff;
    var screen: ?mem.Image = null;
    defer if (screen) |*im| im.deinit();
    if (animation != null and !animation.?.viewer_frames) {
        const width = std.mem.readInt(u16, hdr[6..8], .little);
        const height = std.mem.readInt(u16, hdr[8..10], .little);
        if (@as(usize, width) * height > 64 * 1024 * 1024) return error.ImageTooLarge;
        screen = try mem.Image.init(a, d.Rect(0, 0, width, height), d.XRGB32);
        screen.?.fill((background << 8) | 255);
    }
    var count: usize = 0;
    var result: ?mem.Image = null;
    errdefer if (result) |*im| im.deinit();
    while (c.bytes.len != 0) {
        const tag = try c.byte();
        switch (tag) {
            0x3b => break,
            0x21 => {
                const id = c.byte() catch return error.ShortExtension;
                switch (id) {
                    0xf9 => {
                        // graphiccontrol reads a fixed six bytes, including
                        // the byte count and terminator, regardless of count.
                        const ctl = c.take(6) catch return error.ShortControl;
                        delay = @max(50, @as(i32, std.mem.readInt(u16, ctl[2..4], .little)) * 10);
                        disposal = @truncate(ctl[1] >> 2);
                        transparent = if (ctl[1] & 1 != 0) ctl[4] else null;
                        continue;
                    },
                    0x01 => _ = c.take(13) catch return error.ShortExtension,
                    0xfe => {},
                    0xff => {
                        const size = c.byte() catch return error.ShortData;
                        const app = c.take(size) catch return error.ShortExtension;
                        if (std.mem.eql(u8, app, "NETSCAPE2.0") or std.mem.eql(u8, app, "ANIMEXTS1.0")) {
                            const loop = try c.subblock();
                            if (loop.len == 0) continue;
                            // gif.c takes the loop count from the first image.
                            if (count == 0 and loop.len == 3 and loop[0] == 1) {
                                if (animation) |anim| anim.loops = std.mem.readInt(u16, loop[1..3], .little);
                            }
                        }
                    },
                    else => return error.UnknownExtension,
                }
                try c.blocks(a, null);
            },
            0x2c => {
                const desc = c.take(9) catch return error.ShortDescriptor;
                const width = std.mem.readInt(u16, desc[4..6], .little);
                const height = std.mem.readInt(u16, desc[6..8], .little);
                if (width == 0 or height == 0) return error.BadDimensions;
                const origin = d.Pt(std.mem.readInt(u16, desc[0..2], .little), std.mem.readInt(u16, desc[2..4], .little));
                const local = try c.table(desc[8]);
                const table = if (local.len != 0) local else global;
                const min = c.byte() catch return error.ShortData;
                count += 1;
                if (count > 1 and animation == null) {
                    try c.blocks(a, null);
                    continue;
                }
                if (animation != null and @as(usize, width) * height > 64 * 1024 * 1024) return error.ImageTooLarge;
                var packed_bytes: std.ArrayList(u8) = .empty;
                defer packed_bytes.deinit(a);
                try c.blocks(a, &packed_bytes);
                const indexes = try a.alloc(u8, @as(usize, width) * height);
                defer a.free(indexes);
                if (desc[8] & 64 != 0) {
                    const tmp = try a.alloc(u8, indexes.len);
                    defer a.free(tmp);
                    try decode(packed_bytes.items, min, tmp);
                    var off: usize = 0;
                    for ([_]usize{ 0, 4, 2, 1 }, [_]usize{ 8, 8, 4, 2 }) |start, step| {
                        var y = start;
                        while (y < height) : (y += step) {
                            @memcpy(indexes[y * width ..][0..width], tmp[off..][0..width]);
                            off += width;
                        }
                    }
                } else try decode(packed_bytes.items, min, indexes);
                var im = try ppm.convert(a, width, height, false, opt, Pixels{ .indexes = indexes, .width = width, .table = table });
                if (transparent) |index| {
                    defer im.deinit();
                    var alpha = try mem.Image.init(a, im.r, (im.chan << 8) | 0x48);
                    for (indexes, 0..) |v, i| {
                        const pt = d.Pt(@intCast(i % width), @intCast(i / width));
                        alpha.put(pt, if (v == index) 0 else (im.pixel(pt) << 8) | 255);
                    }
                    result = alpha;
                } else result = im;
                if (screen == null) {
                    // Output channels are byte aligned, so moving the frame
                    // rectangle preserves its row layout and pixel storage.
                    result.?.r = d.rectaddpt(result.?.r, origin);
                    result.?.clipr = result.?.r;
                }
                if (animation) |anim| {
                    if (screen) |canvas| {
                        try anim.frame(a, canvas, result.?, origin, disposal, delay, background);
                    } else {
                        try mem.writememimage(result.?, anim.out);
                        try anim.delays.append(a, delay);
                    }
                    result.?.deinit();
                    result = null;
                    delay = 50;
                    disposal = 0;
                    transparent = null;
                }
            },
            else => {
                std.debug.print("ReadGIF: unknown block type: 0x{x:0>2}\n", .{tag});
                break;
            },
        }
    }
    if (count == 0) return error.NoImage;
    if (animation != null) return null;
    if (count > 1 and name != null) std.debug.print("gif: warning: only writing first image in {d}-image GIF {s}\n", .{ count, name.? });
    return result orelse error.NoImage;
}
test "GIF clear and repeated pattern codes" {
    var out: [3]u8 = undefined;
    try decode(&.{ 0x84, 0x0b }, 2, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &out);
}
test "GIF transparent partial frames restore the prior canvas and reset control flags" {
    const a = std.testing.allocator;
    const hdr = "GIF89a\x02\x00\x01\x00\x80\x00\x00\xff\xff\xff\xff\x00\x00";
    const loop = "\x21\xff\x0bNETSCAPE2.0\x03\x01\x03\x00\x00";
    const red = "\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00";
    const left = "\x2c\x00\x00\x00\x00" ++ red;
    const right = "\x2c\x01\x00\x00\x00" ++ red;
    const data = hdr ++ loop ++ "\x21\xf9\x04\x0c\x07\x00\x00\x00" ++ left ++ right ++ "\x21\xf9\x04\x01\x00\x00\x01\x00" ++ left ++ "\x3b";
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    var anim = Animation{ .out = &out.writer };
    defer anim.delays.deinit(a);
    try animate(a, data, .{ .chan = d.RGB24 }, &anim);
    try std.testing.expectEqual(3, anim.loops);
    try std.testing.expectEqualSlices(i32, &.{ 70, 50, 50 }, anim.delays.items);
    var r = std.Io.Reader.fixed(out.written());
    for (0..3) |i| {
        var im = try mem.readmemimage(a, &r);
        defer im.deinit();
        try std.testing.expectEqual(@as(u32, if (i == 0) 0xff0000 else 0xffffff), im.pixel(d.ZP));
        try std.testing.expectEqual(@as(u32, if (i != 0) 0xff0000 else 0xffffff), im.pixel(d.Pt(1, 0)));
    }
}

test "GIF skips malformed loop payloads and freezes the first image's loop count" {
    const a = std.testing.allocator;
    const header = "GIF89a\x01\x00\x01\x00\x80\x00\x00\xff\xff\xff\xff\x00\x00";
    const app = "\x21\xff\x0bNETSCAPE2.0";
    const tile = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00";
    const data = header ++ app ++ "\x00" ++ app ++ "\x02\x00\x01\x00" ++ tile ++ app ++ "\x03\x01\x04\x00\x00" ++ tile ++ "\x3b";
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    var anim = Animation{ .out = &out.writer };
    defer anim.delays.deinit(a);
    try animate(a, data, .{ .chan = d.RGB24 }, &anim);
    try std.testing.expectEqual(1, anim.loops);
    try std.testing.expectEqual(2, anim.delays.items.len);
}
