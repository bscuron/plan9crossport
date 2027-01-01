const std = @import("std");
const Io = std.Io;
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const ColorSource = struct {
    im: mem.Image,
    pub fn pixel(s: ColorSource, x: usize, y: usize) ![3]i32 {
        const pt = d.addpt(s.im.r.min, d.Pt(@intCast(x), @intCast(y)));
        // The original onechan converter reads the low three bytes of
        // RGBA32, and skips the low byte for ARGB32.
        const c = switch (s.im.chan) {
            d.RGBA32 => s.im.pixel(pt),
            d.ARGB32 => s.im.pixel(pt) >> 8,
            else => s.im.rgba(pt) >> 8,
        };
        return .{ @intCast((c >> 16) & 255), @intCast((c >> 8) & 255), @intCast(c & 255) };
    }
};
const Bits = struct {
    out: *Io.Writer,
    buf: [255]u8 = undefined,
    len: usize = 0,
    bits: u32 = 0,
    count: u5 = 0,
    fn flush(b: *Bits) !void {
        if (b.len == 0) return;
        try b.out.writeByte(@intCast(b.len));
        try b.out.writeAll(b.buf[0..b.len]);
        b.len = 0;
    }
    fn put(b: *Bits, v: u16, n: u5) !void {
        b.bits |= @as(u32, v) << b.count;
        b.count += n;
        while (b.count >= 8) {
            b.buf[b.len] = @truncate(b.bits);
            b.len += 1;
            if (b.len == 255) try b.flush();
            b.bits >>= 8;
            b.count -= 8;
        }
    }
};
fn encode(a: Alloc, w: *Io.Writer, im: mem.Image, depth: u8) !void {
    const min = @max(depth, 2);
    try w.writeByte(min);
    const clear = @as(u16, 1) << @intCast(min);
    var n: u5 = @intCast(min + 1);
    var next = clear + 2;
    var dict: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    defer dict.deinit(a);
    var bits = Bits{ .out = w };
    try bits.put(clear, n);
    var prefix: ?u16 = null;
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            const pt = d.Pt(x, y);
            const byte: u8 = @intCast(if (im.depth <= 8) im.pixel(pt) else mem.encode(d.CMAP8, im.rgba(pt)));
            if (prefix) |prev| {
                const key = (@as(u32, prev) << 8) | byte;
                if (dict.get(key)) |code| {
                    prefix = code;
                    continue;
                }
                try bits.put(prev, n);
                if (next == 4096) {
                    try bits.put(clear, n);
                    dict.clearRetainingCapacity();
                    n = @intCast(min + 1);
                    next = clear + 2;
                } else {
                    if (next == @as(u32, 1) << n) n += 1;
                    try dict.put(a, key, next);
                    next += 1;
                }
            }
            prefix = byte;
        }
    }
    try bits.put(prefix.?, n);
    try bits.put(clear + 1, n);
    if (bits.count != 0) try bits.put(0, 8 - bits.count);
    try bits.flush();
    try w.writeByte(0);
}
fn header(w: *Io.Writer, im: mem.Image, depth: u8, loop: i32) !void {
    try w.writeAll("GIF89a");
    try w.writeInt(u16, @intCast(d.Dx(im.r)), .little);
    try w.writeInt(u16, @intCast(d.Dy(im.r)), .little);
    try w.writeAll(&.{ 0xb0 | (depth - 1), 255, 0 });
    const entries = @as(u32, 1) << @intCast(depth);
    for (0..entries) |idx| {
        const color: u32 = if (im.chan == d.GREY8) @as(u32, @intCast(idx)) * 0x010101 else d.cmap2rgb(@intCast(idx * 255 / (entries - 1)));
        try w.writeInt(u24, @intCast(color), .big);
    }
    if (loop >= 0) {
        try w.writeAll("\x21\xff\x0bNETSCAPE2.0\x03\x01");
        try w.writeInt(u16, @truncate(@as(u32, @intCast(loop))), .little);
        try w.writeByte(0);
    }
}
fn usage() u8 {
    std.debug.print("usage: togif [-l loopcount] [-c 'comment'] [-d Δt (ms)] [-t transparency-index] [file ... [-d Δt] file ...]\n", .{});
    return 1;
}
pub fn run(io: Io, a: Alloc, name: Str, argv: []const [:0]const u8, w: *Io.Writer) !u8 {
    var args = argv;
    var loop: ?i32 = null;
    var comment: ?Str = null;
    var delay: ?u32 = null;
    var trans: ?u8 = null;
    var base: ?d.Point = null;
    var options = true;
    while (true) {
        while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
            // After the first image only delay changes are options, including
            // after --. Other dash-prefixed operands are filenames.
            if (!options and args[0][1] != 'd') break;
            const flag = args[0];
            args = args[1..];
            if (std.mem.eql(u8, flag, "--")) {
                options = false;
                break;
            }
            const arg: Str = if (flag.len > 2) flag[2..] else blk: {
                if (args.len == 0) return usage();
                const v = args[0];
                args = args[1..];
                break :blk v;
            };
            if (flag[1] != 'c' and (arg.len == 0 or (!std.ascii.isDigit(arg[0]) and !(flag[1] == 'l' and arg[0] == '-')))) return usage();
            const n = @import("strtol.zig").atoi(arg);
            switch (flag[1]) {
                'l' => loop = n,
                't' => trans = if (n > 255) return usage() else if (n < 0) null else @intCast(n),
                'd' => delay = if (n < 0) null else @intCast(n),
                'c' => comment = arg,
                else => return usage(),
            }
        }
        const stdin = args.len == 0;
        if (stdin and base != null) return usage();
        var im = try @import("ppm.zig").readConverterInput(io, a, name, if (args.len == 0) null else args[0], .gif) orelse return 1;
        defer im.deinit();
        if (d.Dx(im.r) > 65535 or d.Dy(im.r) > 65535) return error.BadSize;
        if (im.chan != d.GREY1 and im.chan != d.GREY2 and im.chan != d.GREY4 and im.chan != d.GREY8 and im.chan != d.CMAP8) {
            var mapped = try @import("ppm.zig").convert(a, @intCast(d.Dx(im.r)), @intCast(d.Dy(im.r)), false, .{}, ColorSource{ .im = im });
            mapped.r = im.r;
            mapped.clipr = im.r;
            im.deinit();
            im = mapped;
        }
        const depth = @min(im.depth, 8);
        if (base == null) {
            base = im.r.min;
            try header(w, im, depth, if (stdin) -1 else loop orelse if (args.len > 1) @as(i32, 0) else -1);
        }
        const message = comment orelse try std.fmt.allocPrint(a, "Converted by Plan 9 from {s}", .{if (stdin) "<stdin>" else args[0]});
        defer if (comment == null) a.free(message);
        if (message.len != 0) {
            const n = @min(message.len, 255);
            try w.writeAll(&.{ 0x21, 0xfe, @intCast(n) });
            try w.writeAll(message[0..n]);
            try w.writeByte(0);
        }
        if (delay != null or trans != null) {
            try w.writeAll(&.{ 0x21, 0xf9, 4, @intFromBool(trans != null) });
            try w.writeInt(u16, if (delay) |ms| @truncate(@max(1, (ms +| 5) / 10)) else 0, .little);
            try w.writeAll(&.{ trans orelse 0, 0 });
        }
        try w.writeByte(0x2c);
        for ([_]i32{ im.r.min.x -% base.?.x, im.r.min.y -% base.?.y, d.Dx(im.r), d.Dy(im.r) }) |v| try w.writeInt(u16, @truncate(@as(u32, @bitCast(v))), .little);
        try w.writeByte(0);
        try encode(a, w, im, depth);
        if (args.len <= 1) break;
        args = args[1..];
        options = false;
        comment = null;
    }
    try w.writeByte(0x3b);
    return 0;
}
