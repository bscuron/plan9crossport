const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const layout = @import("pic/layout.zig");
const Device = @import("pic/device.zig").Device;
const Context = struct {
    io: Io,
    a: std.mem.Allocator,
    out: *Io.Writer,
    svg: bool,
    tex: bool = false,
    pen: i32 = 9,
    variables: layout.Variables = .{},
    macros: @import("pic/expand.zig").Definitions = .{},
    fn process(c: *Context, source: Str, path_name: Str, depth: usize) anyerror!void {
        var name = path_name;
        if (depth >= 32) return error.IncludeDepth;
        if (!c.svg and !c.tex) try c.out.print(".lf 1 {s}\n", .{name});
        var rest = source;
        var n: usize = 0;
        while (rest.len > 0) {
            const start = rest;
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const line = rest[0..end];
            rest = rest[@min(end + 1, rest.len)..];
            n += 1;
            if (!std.mem.startsWith(u8, line, ".PS")) {
                if (!try @import("pic/expand.zig").lineDirective(line, &n, &name, if (c.svg or c.tex) null else c.out)) try c.out.writeAll(start[0 .. start.len - rest.len]);
                continue;
            }
            const options = std.mem.trimStart(u8, line[3..], " ");
            if (options.len > 0 and options[0] == '<') {
                const path = std.mem.trim(u8, options[1..], " \t\r");
                const included = try Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .unlimited);
                try c.process(included, path, depth + 1);
                if (!c.svg and !c.tex) try c.out.print(".lf {d} {s}\n", .{ n, name });
                continue;
            }
            if (!c.svg and !c.tex) c.macros.source = .{ .out = c.out, .file = name, .line = n + 1 };
            const body = rest;
            var count = rest.len;
            var ending: Str = ".PE";
            while (rest.len > 0) {
                const stop = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                const current = rest[0..stop];
                const len = body.len - rest.len;
                rest = rest[@min(stop + 1, rest.len)..];
                n += 1;
                if (std.mem.startsWith(u8, current, ".PE") or std.mem.startsWith(u8, current, ".PF")) {
                    count = len;
                    ending = current;
                    break;
                }
            }
            var l = layout.Lexer{ .rest = try c.macros.expand(c.io, c.a, body[0..count], 0) };
            var drawing = layout.Layout{ .a = c.a, .vars = &c.variables, .io = c.io, .out = c.out };
            try drawing.parse(&l, 0);
            if (drawing.objects.items.len != 0) {
                if (c.tex) {
                    try @import("pic/tpic.zig").render(c.out, &drawing, options, &c.pen);
                } else {
                    const d = Device.init(c.out, &drawing, options, c.svg);
                    if (c.svg) try @import("pic/svg.zig").render(d, drawing.objects.items) else try @import("pic/troff.zig").render(d, &drawing, line[3..], ending, n + 1);
                }
            }
            if (!c.svg and !c.tex) try c.out.print(".lf {d}\n", .{n + 1});
        }
    }
};
pub fn run(io: Io, gpa: std.mem.Allocator, args: []const [:0]const u8, svg: bool, tex: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Context{ .io = io, .a = a, .svg = svg, .tex = tex, .out = out };
    var files = false;
    for (args) |arg| {
        if (arg.len != 0 and arg[0] == '-') {
            if (arg.len > 1 and arg[1] == 'V') {
                std.debug.print("version July 5, 1993\n", .{});
                return 0;
            }
            continue;
        }
        files = true;
        try c.process(try Io.Dir.cwd().readFileAlloc(io, arg, a, .unlimited), arg, 0);
    }
    if (!files) {
        var buf: [8192]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(io, &buf);
        try c.process(try in.interface.allocRemaining(a, .unlimited), "-", 0);
    }
    return 0;
}
test "svgpic scales and labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .a = a, .svg = true, .out = &out.writer };
    try c.process("before\n.PS\nbox \"A & B\"; arrow; circle fill\n.PE\nafter\n", "-", 0);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "before\n<svg height=\"82.000\" width=\"262.000\""));
    try std.testing.expect(std.mem.find(u8, out.written(), ">A &amp; B</text>") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "</svg>\nafter\n"));
}

test "coordinate macros, bounded loops, and conditionals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .a = a, .svg = true, .out = &out.writer };
    try c.process(".PS\ndefine xy @ (($1)-1)*2, ($2)/2 @\nfor i=1 to 3 do {circle at xy(i,2)}\nif i > 2 then {box} else {ellipse}\n.PE\n", "-", 0);
    try std.testing.expectEqual(3, std.mem.count(u8, out.written(), "<circle"));
    try std.testing.expectEqual(1, std.mem.count(u8, out.written(), "<path"));
}

test "tpic TeX specials use thousandths of an inch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .a = a, .out = &out.writer, .svg = false, .tex = true };
    try c.process(".PS\ncircle\n.PE\n", "-", 0);
    try std.testing.expect(std.mem.find(u8, out.written(), "\\special{ar 250 250 250 250 0.0 6.2832}") != null);
}

test "tpic carries the pen across pictures and expands dots to solid discs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .a = a, .out = &out.writer, .svg = false, .tex = true };
    try c.process(".PS\n.ps 14\nline dotted .1 right .2\n.PE\n.PS\nbox dashed\n.PE\n", "-", 0);
    const text = out.written();
    try std.testing.expectEqual(2, std.mem.count(u8, text, "\\special{pn 14}"));
    try std.testing.expectEqual(3, std.mem.count(u8, text, "\\special{bk}"));
    try std.testing.expect(std.mem.find(u8, text, "\\special{ar 100 -2147483648 7 7 0.0 6.2832}") != null);
    try std.testing.expect(std.mem.find(u8, text, "\\special{pa 99 500}\\special{pa 150 500}") != null);
}

test "pic prints values before rendering and reset keeps user variables across pictures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Io.Writer.Allocating.init(arena.allocator());
    var c = Context{ .io = std.testing.io, .a = arena.allocator(), .out = &out.writer, .svg = false };
    try c.process(
        \\.PS
        \\foo=17; scale=2; reset boxht; print boxht; print boxwid
        \\reset scale; print scale; print boxwid; print Here
        \\.PE
        \\.PS
        \\print boxwid; reset; print boxwid; print sprintf("foo=%g",foo)
        \\.PE
        \\
    , "-", 0);
    try std.testing.expectEqualStrings(".lf 1 -\n0.5\n1.5\n1\n1.5\n0, 0\n.lf 5\n1.5\n0.75\nfoo=17\n.lf 8\n", out.written());
}
