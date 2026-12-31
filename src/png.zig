const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const flate = @import("flate.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const magic = "\x89PNG\r\n\x1a\n";
fn chunk(out: *Io.Writer, name: *const [4]u8, data: Str) !void {
    var crc: std.hash.Crc32 = .init();
    crc.update(name);
    crc.update(data);
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(name);
    try out.writeAll(data);
    try out.writeInt(u32, crc.final(), .big);
}
pub const Info = struct { comment: ?Str = null, gamma: ?u32 = null };
pub fn write(a: Alloc, out: *Io.Writer, im: mem.Image, info: Info, stamp: u32) !void {
    var buf: [13]u8 = @splat(0);
    var channel: [8]u8 = undefined;
    const has_alpha = std.mem.findScalar(u8, d.chantostr(&channel, im.chan).?, 'a') != null;
    std.mem.writeInt(u32, buf[0..4], @intCast(d.Dx(im.r)), .big);
    std.mem.writeInt(u32, buf[4..8], @intCast(d.Dy(im.r)), .big);
    buf[8] = 8;
    buf[9] = if (has_alpha) 6 else 2;
    try out.writeAll(magic);
    try chunk(out, "IHDR", &buf);
    const t = @import("calendar.zig").isoDate(stamp);
    std.mem.writeInt(u16, buf[0..2], 1900 + @as(u16, t[0]), .big);
    @memcpy(buf[2..7], t[1..6]);
    try chunk(out, "tIME", buf[0..7]);
    if (info.gamma) |g| {
        std.mem.writeInt(u32, buf[0..4], g, .big);
        try chunk(out, "gAMA", buf[0..4]);
    }
    if (info.comment) |comment| {
        const data = try std.mem.concat(a, u8, &.{ "Comment\x00", comment });
        defer a.free(data);
        try chunk(out, "tEXt", data);
    }
    var raw = Io.Writer.Allocating.init(a);
    defer raw.deinit();
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        try raw.writer.writeByte(0);
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            const rgba = im.rgba(d.Pt(x, y));
            const alpha = rgba & 255;
            for ([_]u5{ 24, 16, 8 }) |shift| {
                const c = (rgba >> shift) & 255;
                try raw.writer.writeByte(@intCast(if (has_alpha and alpha > 0) @min(c, alpha) * 255 / alpha else c));
            }
            if (has_alpha) try raw.writer.writeByte(@intCast(alpha));
        }
    }
    var input = Io.Reader.fixed(raw.written());
    var packed_bytes = try Io.Writer.Allocating.initCapacity(a, 32768);
    defer packed_bytes.deinit();
    _ = try flate.deflatezlib(a, &input, &packed_bytes.writer, 6);
    var rest: Str = packed_bytes.written();
    while (rest.len != 0) {
        const n = @min(20000, rest.len);
        try chunk(out, "IDAT", rest[0..n]);
        rest = rest[n..];
    }
    try chunk(out, "IEND", "");
}
fn usage() u8 {
    std.debug.print("usage: topng [-c 'comment'] [-g 'gamma'] [file]\n", .{});
    return 1;
}
pub fn topng(io: Io, a: Alloc, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var info: Info = .{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        if (std.mem.eql(u8, flag, "-t")) continue;
        const value: Str = if (flag.len > 2) flag[2..] else blk: {
            if (args.len == 0) return usage();
            const arg = args[0];
            args = args[1..];
            break :blk arg;
        };
        switch (flag[1]) {
            'c' => info.comment = value,
            'g' => {
                const gamma = std.fmt.parseFloat(f64, value) catch return usage();
                if (!(gamma > 0 and gamma < 42949.67296)) return usage();
                info.gamma = @intFromFloat(gamma * 100000);
            },
            else => return usage(),
        }
    }
    const file = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[0], .{});
    defer if (args.len > 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var im = try mem.readmemimage(a, &input.interface);
    defer im.deinit();
    try write(a, out, im, info, @intCast(Io.Timestamp.now(io, .real).toSeconds()));
    return 0;
}
