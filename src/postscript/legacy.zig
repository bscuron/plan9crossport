// Code 39 printer marks and legacy Type 1 font transport formats.
const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-. $/+%*";
const patterns = [_]u9{
    0o064, 0o441, 0o141, 0o540, 0o061, 0o460, 0o160, 0o045, 0o444, 0o144,
    0o411, 0o111, 0o510, 0o031, 0o430, 0o130, 0o015, 0o414, 0o114, 0o034,
    0o403, 0o103, 0o502, 0o023, 0o422, 0o122, 0o007, 0o406, 0o106, 0o026,
    0o601, 0o301, 0o700, 0o221, 0o620, 0o320, 0o205, 0o604, 0o304, 0o250,
    0o242, 0o212, 0o052, 0o224,
};
fn bar(out: *Io.Writer, char: u8, label: bool, right: *u8) !void {
    const c = std.ascii.toUpper(char);
    const pattern = patterns[std.mem.findScalar(u8, alphabet, c) orelse return];
    if (label) try out.print("({c}) l", .{c}) else try out.writeAll("     ");
    var mask: u9 = 0o400;
    for (0..9) |i| {
        const wide = pattern & mask != 0;
        if (i % 2 == 0) {
            if (wide) right.* += 1;
            try out.print(" {d} {s}", .{ right.*, if (wide) "w" else "n" });
            right.* = if (wide) 2 else 1;
        } else right.* += if (wide) @as(u8, 3) else 1;
        mask >>= 1;
    }
    try out.writeByte('\n');
    right.* += 1;
}
pub fn laserbar(args: Args, out: *Io.Writer) !u8 {
    var label = false;
    var path = false;
    var show = false;
    var rotate: f64 = 0;
    var x: f64 = 0;
    var y: f64 = 0;
    var sx: f64 = 1;
    var sy: f64 = 1;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flags = args[i][1..];
        i += 1;
        if (eq(flags, "-")) break;
        for (flags, 0..) |c, j| switch (c) {
            'l' => label = true,
            's' => show = true,
            'n' => path = true,
            'r', 'x', 'y', 'X', 'Y' => {
                const arg: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (i == args.len) return error.Usage;
                    i += 1;
                    break :blk args[i - 1];
                };
                const value = try std.fmt.parseFloat(f64, arg);
                switch (c) {
                    'r' => rotate = value,
                    'x' => x = value * 72,
                    'y' => y = value * 72,
                    'X' => sx = value,
                    'Y' => sy = value,
                    else => unreachable,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (i + 1 != args.len) return error.Usage;
    try out.print("gsave {s}\n", .{if (path) "newpath" else ""});
    if (x != 0 or y != 0) try out.print("{d:.6} {d:.6} moveto\n", .{ x, y });
    if (sx != 1 or sy != 1) try out.print("{d:.6} {d:.6} scale\n", .{ sx, sy });
    if (rotate != 0) try out.print("{d:.6} rotate\n", .{rotate});
    try out.writeAll("/Helvetica findfont 16 scalefont setfont\n/w { 0 rmoveto gsave 3 setlinewidth 0 -72 rlineto stroke grestore } def\n/n { 0 rmoveto gsave 1 setlinewidth 0 -72 rlineto stroke grestore } def\n/l { gsave 2 -88 rmoveto show grestore } def\n");
    var right: u8 = 0;
    try bar(out, '*', false, &right);
    for (args[i]) |c| try bar(out, c, label, &right);
    try bar(out, '*', false, &right);
    if (show) try out.writeAll("showpage ");
    try out.writeAll("grestore\n");
    return 0;
}

fn convert(input: *Io.Reader, out: *Io.Writer, mac: bool, debug: bool) !void {
    var offset: u64 = 0;
    while (true) {
        var count: usize = 0;
        var kind: u8 = 0;
        if (mac) {
            count = try input.takeInt(u32, .big);
            kind = try input.takeByte();
            _ = try input.takeByte();
        } else {
            if (try input.takeByte() != 128) return error.InvalidFontHeader;
            kind = try input.takeByte();
            if (kind == 3) return;
            count = try input.takeInt(u32, .little);
        }
        if (debug) {
            std.debug.print("blocktype = {d}, blocksize = {d}\n", .{ kind, count });
            if (!mac) std.debug.print("start=0{o}, end=0{o}\nstart={d}, end={d}\n", .{ offset, offset + count + 6, offset, offset + count + 6 });
        }
        offset += count + 6;
        if (mac) {
            if (kind == 5) return;
            const header: usize = if (kind == 0) 6 else 2;
            if (count < header) return error.InvalidFontLength;
            count -= header;
            if (kind == 0) {
                try input.discardAll(count);
                continue;
            }
        }
        switch (kind) {
            1 => for (0..count) |_| {
                const byte = try input.takeByte();
                try out.writeByte(if (byte == '\r') '\n' else byte);
            },
            2 => for (1..count + 1) |n| {
                const hex = "0123456789ABCDEF";
                const byte = try input.takeByte();
                try out.writeAll(&.{ hex[byte >> 4], hex[byte & 15] });
                if (n % 40 == 0) try out.writeByte('\n');
            },
            else => return error.UnknownFontResource,
        }
    }
}
pub fn font(io: Io, args: Args, mac: bool, out: *Io.Writer) !u8 {
    var debug = false;
    var ignore = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        for (args[i][1..]) |c| switch (c) {
            'D' => debug = true,
            'I' => ignore = true,
            else => return error.Usage,
        };
    }
    const files: Args = if (i == args.len) &.{"-"} else args[i..];
    for (files) |name| {
        const stdin = eq(name, "-");
        const f = if (stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(io, name, .{});
        defer if (!stdin) f.close(io);
        var buf: [8192]u8 = undefined;
        var reader = f.readerStreaming(io, &buf);
        convert(&reader.interface, out, mac, debug) catch |err| {
            if (!ignore) return err;
        };
    }
    return 0;
}
test "IBM and Macintosh Type 1 segments have matching ASCII and hex output" {
    const mac = "\x00\x00\x00\x05\x01\x00ab\r\x00\x00\x00\x04\x02\x00\xaa\xbb\x00\x00\x00\x02\x05\x00";
    const ibm = "\x80\x01\x03\x00\x00\x00ab\r\x80\x02\x02\x00\x00\x00\xaa\xbb\x80\x03";
    for ([_]Str{ ibm, mac }, 0..) |file, i| {
        var r = Io.Reader.fixed(file);
        var output = Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        try convert(&r, &output.writer, i == 1, false);
        try std.testing.expectEqualStrings("ab\nAABB", output.written());
    }
}
test "Code 39 uppercases label and skips unsupported characters" {
    var buf: [1024]u8 = undefined;
    var output = Io.Writer.fixed(&buf);
    _ = try laserbar(&.{ "-lns", "9a?" }, &output);
    try std.testing.expect(std.mem.find(u8, output.buffered(), "(A) l 3 w 3 n 2 n 4 n 3 w") != null);
    try std.testing.expect(std.mem.endsWith(u8, output.buffered(), "showpage grestore\n"));
}
