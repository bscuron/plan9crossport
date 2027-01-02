const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const layout = @import("pic/layout.zig");
const Device = @import("pic/device.zig").Device;
const mapping = @import("pic/trace.zig");
const Context = struct {
    program: Str = "pic",
    history: mapping.History = .{},
    warnings: u8 = 0,
    io: Io,
    a: std.mem.Allocator,
    out: *Io.Writer,
    svg: bool,
    tex: bool = false,
    pen: i32 = 9,
    variables: layout.Variables = .{},
    previous: layout.Previous = .{},
    format_args: [5]f64 = @splat(0),
    macros: @import("pic/expand.zig").Definitions = .{ .pic_controls = true },
    fn report(c: *Context, pushed_newline: bool, file: Str, line: usize, rest: ?Str, err: ?anyerror, comptime fmt: Str, args: anytype) !void {
        try c.out.flush();
        std.debug.print("{s}: ", .{c.program});
        std.debug.print(fmt, args);
        if (err) |e| {
            const message = @import("metadata.zig").errorText(e);
            if (c.tex) std.debug.print(" ({s})", .{message}) else std.debug.print("???: {s}\n", .{message});
        }
        if (c.tex) std.debug.print(" near line {d}, file {s}\n", .{ line -| 1, file }) else std.debug.print(" near {s}:{d}\n", .{ file, line });
        c.history.context(rest, pushed_newline);
    }
    fn diagnose(c: *Context, file: Str, line: usize, rest: ?Str, err: ?anyerror, comptime fmt: Str, args: anytype) !void {
        try c.report(false, file, line, rest, err, fmt, args);
        return error.PictureFailed;
    }

    fn recoverStatements(drawing: *layout.Layout, text: Str) !bool {
        var input = layout.Lexer{ .rest = text };
        drawing.parse(&input, 0) catch |err| switch (err) {
            error.PictureWarning, error.Syntax, error.UnknownStatement => return false,
            else => return err,
        };
        return true;
    }

    fn process(c: *Context, source: Str, path_name: Str, depth: usize) anyerror!void {
        var name = path_name;
        if (depth >= 32) return error.IncludeDepth;
        if (!c.svg and !c.tex) try c.out.print(".lf 1 {s}\n", .{name});
        var rest = source;
        var n: usize = 0;
        document: while (rest.len > 0) {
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
                var fields = std.mem.tokenizeAny(u8, options[1..], " \t\r");
                const path = fields.next() orelse return error.MissingCopySource;
                const included = Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .unlimited) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => return err,
                    else => return c.diagnose(name, n + 1, null, err, "can't open {s}", .{path}),
                };
                try c.process(included, path, depth + 1);
                if (!c.svg and !c.tex) try c.out.print(".lf {d} {s}\n", .{ n, name });
                continue;
            }
            const first = n + 1;
            c.macros.source = .{ .out = c.out, .file = name, .line = n + 1 };
            const body = rest;
            var count = rest.len;
            var ending: Str = ".PE";
            while (rest.len > 0) {
                const stop = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                const current = rest[0..stop];
                const len = body.len - rest.len;
                rest = rest[@min(stop + 1, rest.len)..];
                n += 1;
                if (stop < body.len - len and (std.mem.startsWith(u8, current, ".PE") or std.mem.startsWith(u8, current, ".PF"))) {
                    count = len;
                    ending = current;
                    break;
                }
            }
            const eof = count == body.len;
            if (eof) count = if (std.mem.findScalarLast(u8, body, '\n')) |i| i + 1 else 0;
            const history = c.history;
            var trace = mapping.Trace{ .history = &c.history };
            c.macros.trace = &trace;
            defer c.macros.trace = null;
            var expanded = try c.macros.expand(c.io, c.a, body[0..count], 0);
            var l = layout.Lexer{ .rest = expanded };
            const directives = !c.svg and !c.tex;
            var drawing = layout.Layout{ .tex = c.tex, .format_args = c.format_args, .previous = c.previous, .a = c.a, .vars = &c.variables, .io = c.io, .out = c.out, .source_trace = if (directives) &trace else null, .expanded = expanded, .part_source = body[0..count], .macros = &c.macros };
            defer c.format_args = drawing.format_args;
            while (true) {
                drawing.parse(&l, 0) catch |err| {
                    expanded = drawing.expanded;
                    if (err == error.CopyFailed) break;
                    if (drawing.recovering and (err == error.PictureWarning or err == error.Syntax or err == error.UnknownStatement)) break;
                    // A warning can discard a closing parenthesis or the
                    // rest of a coordinate pair. Keep the original diagnostic.
                    if (err != error.PictureWarning and !(err == error.Syntax and drawing.warning_input != null)) return err;
                    c.previous = drawing.previous;
                    if (drawing.warning_input) |input| {
                        l = input;
                        drawing.warning_input = null;
                    }
                    // eprint consumes the rest of that physical input line,
                    // then the injected .PE returns control to the roff reader.
                    const pushed_newline = drawing.warning_lookahead == .character and std.mem.startsWith(u8, l.rest, "\n");
                    const lookahead = if (drawing.warning_lookahead == .token) l.take() else "";
                    if (pushed_newline) l.rest = l.rest[1..];
                    drawing.warning_lookahead = .token;
                    // Locate the terminator itself, before any return from copy.
                    const consumed = expanded.len - l.rest.len;
                    var offset = consumed -| 1;
                    if (directives) try trace.emit(c.out, offset);
                    const change = trace.locate(&offset);
                    const pushed = drawing.pushed_offset != null and (change == null or change.?.origin.resume_at == null);
                    const active = if (pushed) body else body[@min(drawing.part_offset, body.len)..];
                    const origin = if (pushed)
                        mapping.Origin{ .file = name, .first = first, .input = active }
                    else if (change) |event|
                        event.origin
                    else
                        mapping.Origin{ .file = name, .first = c.macros.source.?.line, .input = active };
                    // locate maps the last token byte into the input. Inside a
                    // macro it already points past the invocation. A bare
                    // name also reads and pushes back the next character.
                    // eprint prints that character before reading the file,
                    // so a pushed newline moves recovery to the next line.
                    var advance = consumed > 0;
                    var bare_newline = false;
                    if (!pushed) if (change) |event| {
                        if (event.macro != .none and consumed <= event.replacement_end.?) {
                            bare_newline = event.macro == .bare and offset < origin.input.len and origin.input[offset] == '\n';
                            advance = bare_newline;
                        }
                    };
                    offset = @min(if (pushed) drawing.pushed_offset.? else offset + @as(usize, @intFromBool(advance)), origin.input.len);
                    const prefix = origin.input[0..offset];
                    const at = origin.first + std.mem.countScalar(u8, prefix, '\n');
                    const tail = if (origin.resume_at != null) origin.input[offset..] else active[@min(offset, active.len)..];
                    c.history = history;
                    c.history.add(body[0 .. body.len - active.len]);
                    if (origin.resume_at) |pos| c.history.add(active[0..@min(active.len, pos)]);
                    if (tail.len == 0 and change != null and change.?.thru != null) {
                        c.history = trace.thruHistory(change.?.thru.?, expanded, consumed);
                    } else if (pushed or (change != null and change.?.replacement_end != null)) {
                        // The scanner remembers both a macro invocation and
                        // its replacement. A thru row contributes just the
                        // expanded template. Recovery still uses the file.
                        const newline = consumed > 0 and expanded[consumed - 1] == '\n';
                        const end_of_line = consumed - @as(usize, @intFromBool(newline));
                        const physical = std.mem.trimEnd(u8, prefix, "\n");
                        if (pushed) c.history.add("\n") else if (std.mem.findScalarLast(u8, physical, '\n')) |i| c.history.add(prefix[0 .. i + 1]);
                        c.history.add(try trace.context(c.a, expanded, end_of_line));
                        if (newline and !pushed_newline) c.history.add("\n");
                    } else c.history.add(prefix[0..prefix.len -| @as(usize, @intFromBool(pushed_newline))]);
                    try c.report(pushed_newline or bare_newline, origin.file, at, tail, null, "{s}", .{drawing.warning.?});
                    c.history = .{};
                    c.history.add("\n.PE\n");
                    c.warnings +|= 1;
                    const skip = @min(std.mem.sliceTo(tail, '\n').len + 1, tail.len, 199);
                    if (origin.resume_at != null) {
                        // An injected .PE is ignored in a copy. Only a
                        // complete statement can resume parsing, and yyerror
                        // suppresses later warnings in this picture.
                        if (lookahead.len != 0 and !std.mem.eql(u8, lookahead, ";")) break;
                        drawing.recovering = true;
                        if (change.?.thru) |thru| {
                            // The physical line read by eprint is already
                            // ahead of any pending statements in this row.
                            const row_end = change.?.replacement_end.?;
                            if (row_end > consumed and !try recoverStatements(&drawing, expanded[consumed..row_end])) break;
                            var remaining = tail[skip..];
                            if (try c.macros.swallowedStop(c.io, c.a, thru, tail[0..skip], &remaining)) |rows| {
                                if (!try recoverStatements(&drawing, rows)) break;
                                const replayed = tail.len - skip - remaining.len;
                                l.rest = expanded[@min(expanded.len, row_end + replayed)..];
                            } else l.rest = expanded[trace.afterRow(thru, row_end, offset + skip)..];
                        } else if (change.?.macro != .none) {
                            // eprint reads the file directly. The remainder
                            // of a pushed macro still runs, immediately joined
                            // to the first byte after the discarded line.
                            // Keep subsequent .lf offsets in the expanded text.
                            const next = @min(expanded.len, trace.afterMacro(change.?, offset + skip));
                            const pending = expanded[consumed..@max(consumed, change.?.replacement_end.?)];
                            if (pending.len > 0) {
                                const resumed = try c.a.dupe(u8, expanded);
                                @memcpy(resumed[next - pending.len .. next], pending);
                                drawing.expanded = resumed;
                            }
                            l.rest = drawing.expanded[next - pending.len ..];
                        } else l.rest = l.rest[@min(skip, l.rest.len)..];
                        continue;
                    }
                    n = at -| 1;
                    rest = tail[skip..];
                    if (directives) try c.out.print(".lf {d}\n", .{at});
                    continue :document;
                };
                break;
            }
            expanded = drawing.expanded;
            c.previous = drawing.previous;
            if (directives) try trace.emit(c.out, expanded.len);
            if (drawing.copied_warning) |warning| {
                c.history.add("\n");
                c.history.add(warning.context);
                if (!warning.newline) c.history.add("\n");
                try c.report(warning.newline, warning.file, warning.line, warning.rest, null, "{s}", .{drawing.warning.?});
                c.warnings +|= 1;
            }
            if (trace.failure) |failure| {
                var offset = expanded.len;
                const change = trace.locate(&offset) orelse return failure.err;
                const origin = change.origin;
                const line_number = origin.first + std.mem.countScalar(u8, origin.input[0..offset], '\n');
                const source_tail = if (drawing.failure_tail) |tail|
                    (if (tail.len == 0) body[count..] else tail)
                else if (origin.resume_at == null)
                    body[@min(body.len, drawing.part_offset + offset)..]
                else
                    origin.input[offset..];
                return c.diagnose(origin.file, line_number, source_tail, failure.err, "can't open file {s}", .{failure.path});
            }
            c.history.add(body[count .. body.len - rest.len]);
            if (eof) return c.diagnose(name, first + std.mem.countScalar(u8, body, '\n'), "", null, "end of file inside .PS/.PE", .{});
            if (drawing.warning == null and drawing.objects.items.len != 0) {
                if (c.tex) {
                    try @import("pic/tpic.zig").render(c.out, &drawing, line[3..], &c.pen);
                } else {
                    const d = Device.init(c.out, &drawing, line[3..], c.svg);
                    if (c.svg) try @import("pic/svg.zig").render(d, drawing.objects.items) else try @import("pic/troff.zig").render(d, &drawing, line[3..], ending, n + 1);
                }
            }
            if (!c.svg and !c.tex) try c.out.print(".lf {d}\n", .{n + 1});
        }
    }
};
pub fn run(io: Io, gpa: std.mem.Allocator, program: Str, args: []const [:0]const u8, svg: bool, tex: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Context{ .program = program, .io = io, .a = a, .svg = svg, .tex = tex, .out = out };
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    const def = try std.fmt.allocPrint(a, "/{d}/", .{pid});
    c.history.add(def);
    try c.macros.map.put(a, "pid", def[1 .. def.len - 1]);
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
        const data = Io.Dir.cwd().readFileAlloc(io, arg, a, .unlimited) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {
                std.debug.print("{s}: can't open {s}\n", .{ program, arg });
                return 1;
            },
        };
        c.process(data, arg, 0) catch |err| return if (err == error.PictureFailed) 1 else err;
    }
    if (!files) {
        var buf: [8192]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(io, &buf);
        c.process(try in.interface.allocRemaining(a, .unlimited), "-", 0) catch |err| return if (err == error.PictureFailed) 1 else err;
    }
    return c.warnings;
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

test "pic svgpic and tpic interpolate between named and numbered corners with optional words" {
    for (0..3) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var out = Io.Writer.Allocating.init(arena.allocator());
        var c = Context{ .io = std.testing.io, .a = arena.allocator(), .out = &out.writer, .svg = mode == 1, .tex = mode == 2 };
        try c.process(
            \\.PS
            \\A: box wid 2 ht 2 at 1,1
            \\B: box wid 2 ht 2 at 5,5
            \\M: .25 of the way between right of the 1st box and left of the last box
            \\print M
            \\print the top of the last box
            \\print the last box.wid
            \\line solid from M to 1/2 of the way between A and B
            \\print last line.end
            \\print "of the way"
            \\.PE
            \\
        , "-", 0);
        try std.testing.expectEqual(0, c.warnings);
        try std.testing.expect(std.mem.find(u8, out.written(), "2.5, 2\n5, 6\n2\n3, 3\nof the way\n") != null);
    }
}

test "picture macros preserve literal arguments and require adjacent parentheses" {
    for (0..3) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var out = Io.Writer.Allocating.init(arena.allocator());
        var c = Context{ .io = std.testing.io, .a = arena.allocator(), .out = &out.writer, .svg = mode == 1, .tex = mode == 2 };
        try c.process(
            \\.PS
            \\define show @print "<$1>|<$2>|<$3>"@
            \\show( leading , trailing  ,(1, 2))
            \\show()
            \\show
            \\define twice @2*@
            \\print twice (4+5)
            \\define wrap @show([$1], <$2>)@
            \\wrap( spaced ,(a,b))
            \\define words @print $1; print $2@
            \\words("ab,cd", "ef")
            \\show(a\,b,c)
            \\.PE
            \\
        , "-", 0);
        try std.testing.expectEqual(0, c.warnings);
        const expected =
            \\< leading >|< trailing  >|<(1, 2)>
            \\<>|<>|<>
            \\<$1>|<$2>|<$3>
            \\18
            \\<[ spaced ]>|< <(a,b)>>|<>
            \\ab,cd
            \\ef
            \\<a\>|<b>|<c>
            \\
        ;
        try std.testing.expectEqualStrings(if (mode == 0) ".lf 1 -\n" ++ expected ++ ".lf 14\n" else expected, out.written());
    }
}

test "picture macros take arguments from the caller after nested name expansion" {
    for (0..3) |mode| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var out = Io.Writer.Allocating.init(arena.allocator());
        var c = Context{ .io = std.testing.io, .a = arena.allocator(), .out = &out.writer, .svg = mode == 1, .tex = mode == 2 };
        try c.process(
            \\.PS
            \\define show @print "<$1>|<$2>"@
            \\define apply @$1@
            \\define invoke @apply(show)@
            \\apply(show)(left,right)
            \\apply(apply)(show)( spaced ,(x,y))
            \\invoke()(end,yes)
            \\apply(show)()
            \\define firstcall @apply(apply)(show)@
            \\firstcall()(three,frames)
            \\.PE
            \\
        , "-", 0);
        try std.testing.expectEqual(0, c.warnings);
        const expected = "<left>|<right>\n< spaced >|<(x,y)>\n<end>|<yes>\n<>|<>\n<three>|<frames>\n";
        try std.testing.expectEqualStrings(if (mode == 0) ".lf 1 -\n" ++ expected ++ ".lf 12\n" else expected, out.written());
    }
}

test "pic skips input changes in inactive branches and resumes macro expansion in loops" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = Io.Writer.Allocating.init(arena.allocator());
    var c = Context{ .io = t.io, .a = arena.allocator(), .out = &out.writer, .svg = false };
    try c.process(
        \\.PS
        \\define mark {print 1}
        \\if 0 then {copy "missing-pic-file"}
        \\if 0 then {define mark {print 99}}
        \\mark
        \\for i=1 to 2 do {if i==1 then {define mark {print 2}} else {define mark {print 3}}
        \\mark}
        \\mark
        \\.PE
        \\
    , "-", 0);
    try t.expectEqualStrings(".lf 1 -\n1\n2\n3\n3\n.lf 10\n", out.written());
}
