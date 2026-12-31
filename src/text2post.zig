// Unicode text filter. The high byte of each rune selects a PostScript font
// and the low byte indexes the glyph in that font.
const std = @import("std");
const ps = @import("postscript/setup.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Args = []const [:0]const u8;
const fonts = blk: {
    var list: [45]Str = @splat("");
    for (&list, 0..) |*name, i| {
        if (i <= 5 or (i >= 0x1d and i <= 0x2b)) name.* = std.fmt.comptimePrint("DejaVuSans{X:0>2}", .{i});
    }
    list[44] = "Courier";
    break :blk list;
};
const Text = struct {
    psout: ps.Output,
    used: [fonts.len]bool = @splat(false),
    printed: usize = 0,
    active: bool = false,
    page: usize = 0,
    line: usize = 0,
    col: usize = 0,
    in_string: bool = false,
    tabs: usize = 0,
    spaces: usize = 0,
    prev: ?u8 = null,
    face: usize = 0,
    fn name(t: *Text, index: usize) Str {
        return if (index == 0) t.psout.opt.primary else if (index < fonts.len) fonts[index] else "";
    }
    fn start(t: *Text) !void {
        if (!t.in_string and t.active) try t.psout.out.writeByte('(');
        t.in_string = true;
    }
    fn finish(t: *Text) !void {
        if (t.in_string and t.active) try t.psout.out.writeAll(") show ");
        t.in_string = false;
    }
    fn space(t: *Text, tab: bool) !void {
        const count = if (tab) &t.tabs else &t.spaces;
        if (count.* == 0) return;
        try t.finish();
        if (t.active) try t.psout.out.print("{d} {s} ", .{ count.*, if (tab) "tab" else "sp" });
        count.* = 0;
    }
    fn endPage(t: *Text) !void {
        if (t.active) try t.psout.out.print("cleartomark\nshowpage\nsaveobj restore\n%%EndPage: {d} {d}\n", .{ t.page, t.printed });
        t.active = false;
        t.line = 0;
        t.col = 0;
    }
    fn endLine(t: *Text) !void {
        try t.start();
        if (t.active) try t.psout.out.writeAll(")l\n");
        t.in_string = false;
        t.prev = null;
        t.col = 1;
        t.spaces = 0;
        t.tabs = 0;
        t.line += 1;
    }
    fn input(t: *Text, data: Str) !void {
        t.page = 0;
        t.used[0] = true;
        var rest = data;
        const w = t.psout.out;
        while (@import("utf.zig").decode(rest)) |r| {
            rest = rest[r.width..];
            const face: usize = r.value >> 8;
            const c: u8 = @truncate(r.value);
            if (t.line == 0) {
                t.page += 1;
                t.line = 1;
                t.col = 1;
                t.active = ps.selected(t.psout.opt.pages, t.page);
                if (t.active) {
                    t.printed += 1;
                    try w.print("%%Page: {d} {d}\n/saveobj save def\nmark\n{d} pagesetup\n", .{ t.page, t.printed, t.printed });
                }
            }
            if (t.line == 1 and t.col == 1) {
                t.face = if (t.name(face).len == 0) 0 else face;
                t.used[t.face] = true;
                if (t.active) try w.print(" /{s} f\n", .{t.name(t.face)});
            }
            switch (r.value) {
                ' ' => {
                    try t.space(true);
                    if (t.face > 0) {
                        t.spaces += 1;
                        continue;
                    }
                },
                '\n', 12 => {
                    try t.endLine();
                    if (t.line > t.psout.opt.lines or r.value == 12) try t.endPage();
                    continue;
                },
                '\t' => {
                    try t.space(false);
                    t.tabs += 1;
                    t.col += 1;
                    t.prev = null;
                    continue;
                },
                8 => {
                    if (t.prev) |last| {
                        try t.finish();
                        if (t.active) {
                            try w.writeByte('(');
                            try ps.character(w, last);
                            try w.writeAll(") stringwidth pop neg 0 rmoveto ");
                        }
                    }
                    t.col += 1;
                    t.prev = null;
                    continue;
                },
                else => {},
            }
            t.col += 1;
            if (t.name(face).len == 0) {
                try t.space(false);
                try t.space(true);
                try t.finish();
                if (t.active) try w.writeAll("pw ");
                t.prev = null;
                continue;
            }
            if (face != t.face) {
                try t.finish();
                if (t.active) try w.print("/{s} f\n", .{t.name(face)});
                t.used[face] = true;
                t.face = face;
            }
            try t.space(false);
            try t.space(true);
            try t.start();
            if (t.active) try ps.character(w, c);
            t.prev = c;
        }
        if (t.line != 0) {
            if (t.col != 1) {
                std.debug.print("premature EOF: newline appended\n", .{});
                try t.endLine();
            }
            try t.endPage();
        }
    }
    fn trailer(t: *Text) !void {
        const out = t.psout.out;
        try out.writeAll("%%Trailer\ndone\n%%DocumentFonts:");
        for (t.used, 0..) |used, i| if (used) {
            try out.print(" {s}", .{t.name(i)});
        };
        try out.print("\n%%Pages: {d}\n", .{t.printed});
    }
};
pub fn convert(io: Io, gpa: Alloc, root: Str, tabstop: ?Str, args: Args, source: ?Str, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var opt: ps.Options = .{ .text = true };
    const i = try opt.parse(args);
    var t: Text = .{ .psout = .{ .a = a, .io = io, .root = root, .out = out, .opt = opt } };
    const width = std.fmt.parseInt(u16, tabstop orelse "8", 0) catch 8;
    try t.psout.setup(false, if (width == 0) 8 else width);
    try out.writeAll("%%EndSetup\n");
    if (source) |data| try t.input(data) else if (i == args.len) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        try t.input(try r.interface.allocRemaining(a, .unlimited));
    }
    for (args[i..]) |file| {
        const data = Io.Dir.cwd().readFileAlloc(io, file, gpa, .unlimited) catch {
            std.debug.print("cannot open file {s}\n", .{file});
            continue;
        };
        defer gpa.free(data);
        try t.input(data);
    }
    try t.trailer();
    return 0;
}
test "text font transitions, tab, backspace and page list" {
    const t = std.testing;
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    _ = try convert(t.io, t.allocator, ".", null, &.{"-o2"}, "skip\x0cA\tB\x08C\nxΩ\n", &output.writer);
    const result = output.written();
    try t.expect(std.mem.find(u8, result, "%%Page: 2 1") != null);
    try t.expect(std.mem.find(u8, result, "(A) show 1 tab (B) show (B) stringwidth pop neg 0 rmoveto (C)l") != null);
    try t.expect(std.mem.endsWith(u8, result, "%%DocumentFonts: DejaVuSans00 DejaVuSans03\n%%Pages: 1\n"));
}
