// Shared PostScript document options, prologues and string encoding.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Format = @import("../floatfmt.zig").Format;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn selected(pages: Str, n: usize) bool {
    if (n == 0) return false;
    if (pages.len == 0) return true;
    var ranges = std.mem.tokenizeScalar(u8, pages, ',');
    while (ranges.next()) |range| {
        var parts = std.mem.splitScalar(u8, range, '-');
        const start = parts.next().?;
        const first = if (start.len == 0) 1 else std.fmt.parseInt(usize, start, 10) catch continue;
        if (n == first) return true;
        const end = parts.next() orelse continue;
        if (n > first and (end.len == 0 or n <= (std.fmt.parseInt(usize, end, 10) catch continue))) return true;
    }
    return false;
}
pub const Options = struct {
    forms: i32 = 1,
    copies: i32 = 1,
    aspect: f64 = 1,
    mag: f64 = 1,
    landscape: bool = false,
    x: f64 = 0.25,
    y: f64 = 0.25,
    extra: ?Str = null,
    pages: Str = "",
    text: bool = false,
    pointsize: i32 = 10,
    lines: usize = 66,
    primary: Str = "DejaVuSans00",
    pub fn parse(opt: *Options, args: []const [:0]const u8) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const arg = args[i];
            i += 1;
            if (eq(arg, "--")) break;
            if (eq(arg, "-d")) continue;
            const value: Str = if (arg.len > 2) arg[2..] else blk: {
                if (i == args.len) return error.Usage;
                i += 1;
                break :blk args[i - 1];
            };
            switch (arg[1]) {
                'n' => opt.forms = try std.fmt.parseInt(i32, value, 10),
                'c' => opt.copies = try std.fmt.parseInt(i32, value, 10),
                'a' => opt.aspect = try std.fmt.parseFloat(f64, value),
                'm' => opt.mag = try std.fmt.parseFloat(f64, value),
                'x' => opt.x = try std.fmt.parseFloat(f64, value),
                'y' => opt.y = try std.fmt.parseFloat(f64, value),
                'p' => opt.landscape = value.len > 0 and value[0] == 'l',
                'P' => opt.extra = value,
                'o' => opt.pages = value,
                'f' => if (opt.text) {
                    opt.primary = value;
                } else return error.Usage,
                'l' => if (opt.text) {
                    opt.lines = try std.fmt.parseInt(usize, value, 10);
                } else return error.Usage,
                's' => if (opt.text) {
                    opt.pointsize = try std.fmt.parseInt(i32, value, 10);
                } else return error.Usage,
                else => return error.Usage,
            }
        }
        return i;
    }
};
pub const Output = struct {
    a: std.mem.Allocator,
    io: Io,
    root: Str,
    out: *Io.Writer,
    opt: Options,
    pub fn include(d: *Output, path: Str, name: Str) !void {
        const file = try std.fs.path.join(d.a, &.{ d.root, path, name });
        const f = try Io.Dir.cwd().openFile(d.io, file, .{});
        defer f.close(d.io);
        var buf: [8192]u8 = undefined;
        var reader = f.readerStreaming(d.io, &buf);
        _ = try reader.interface.streamRemaining(d.out);
    }
    pub fn param(d: *Output, name: Str, value: f64) !void {
        var buf: [600]u8 = undefined;
        const text = try (Format{}).render(&buf, @abs(value));
        try d.out.print("/{s} {s}{s} def\n", .{ name, if (value < 0) "-" else "", text });
    }
    pub fn setup(d: *Output, graphics: bool, tabstop: usize) !void {
        const out = d.out;
        const path = "postscript/prologues";
        try out.writeAll("%!PS-Adobe-2.0\n%%Version: 0.1\n%%DocumentFonts: (atend)\n%%Pages: (atend)\n%%EndComments\n");
        try d.include(path, if (d.opt.text) "postprint.ps" else "dpost.ps");
        if (graphics) try d.include(path, "draw.ps");
        try d.include(path, "roundpage.ps");
        if (d.opt.text) {
            try out.writeAll("/f {findfont pointsize scalefont setfont} bind def\n/tabwidth /Courier f (");
            for (0..tabstop) |_| try out.writeByte('n');
            try out.writeAll(") stringwidth pop def\n/tab {tabwidth 0 ne {currentpoint 3 1 roll exch tabwidth mul add tabwidth\n\tdiv truncate tabwidth mul exch moveto} if} bind def\n");
            try out.print("/spacewidth /{s} f ( ) stringwidth pop def\n", .{d.opt.primary});
            try out.writeAll("/sp {spacewidth mul 0 rmoveto} bind def\n");
        }
        try out.writeAll("%%EndProlog\n%%BeginSetup\nmark\n");
        const opt = d.opt;
        if (opt.forms > 1) try out.print("%%FormsPerPage: {d}\n/formsperpage {d} def\n", .{ opt.forms, opt.forms });
        if (opt.aspect != 1) try d.param("aspectratio", opt.aspect);
        if (opt.copies != 1) try out.print("/#copies {d} store\n", .{opt.copies});
        if (opt.landscape) try out.writeAll("/landscape true def\n");
        if (opt.mag != 1) try d.param("magnification", opt.mag);
        if (opt.pointsize != 10) try out.print("/pointsize {d} def\n", .{opt.pointsize});
        if (opt.x != 0.25) try d.param("xoffset", opt.x);
        if (opt.y != 0.25) try d.param("yoffset", opt.y);
        try d.include(path, "Latin1.enc");
        if (opt.extra) |extra| try out.print("{s}\n", .{extra});
        try out.writeAll("setup\n");
        if (opt.forms > 1) {
            try d.include(path, "forms.ps");
            try out.print("{d} setupforms \n", .{opt.forms});
        }
        if (opt.text) try d.include(path, "pjw.char.ps");
    }
};
pub fn character(out: *Io.Writer, c: u8) !void {
    if (c < 32 or c > 126) try out.print("\\{o:0>3}", .{c}) else {
        if (c == '(' or c == ')' or c == '\\') try out.writeByte('\\');
        try out.writeByte(c);
    }
}
