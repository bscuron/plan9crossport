//! Interpreter for plot(7). The offscreen backend writes a Plan 9 image.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const canvas = @import("plot/canvas.zig");
const Canvas = canvas.Canvas;
const XY = canvas.XY;
const mem = @import("memdraw.zig");
const viewer = @import("imageview.zig");
const Font = @import("font.zig").Font;
const Window = @import("window.zig").Window;
const Env = std.process.Environ.Map;
const Display = struct {
    win: Window,
    screen: mem.Image,
    front: ?mem.Image = null,
    view: viewer.View = .{},
    fn open(display: *Display, io: Io, a: std.mem.Allocator, env: *const Env, c: *Canvas) !void {
        const r = c.image.r;
        try display.win.openResizable(io, a, env, "plot", @intCast(r.max.x), @intCast(r.max.y));
        errdefer display.win.close();
        display.screen = try mem.Image.init(a, r, @import("draw.zig").XRGB32);
        display.view = .{};
        display.front = null;
    }
    fn close(display: *Display) void {
        display.win.close();
        display.screen.deinit();
        if (display.front) |*im| im.deinit();
    }
    fn show(display: *Display, c: *Canvas, wait: bool) !void {
        try display.showTimed(c, wait, null);
    }
    const Timer = struct { io: Io, start: Io.Timestamp, delay: i32 };
    fn showTimed(display: *Display, c: *Canvas, wait: bool, timer: ?Timer) !void {
        if (display.front) |im| @memcpy(im.data, c.image.data);
        try display.events(c.image, wait, timer, true);
    }
    // Only the reader task blocks. Keep all native window operations on
    // the UI thread, and redraw the published frame in double-buffer mode.
    fn pending(display: *Display, io: Io, c: *Canvas, done: *Io.Event) !void {
        const image = display.front orelse c.image;
        while (!done.isSet()) {
            if (try display.win.waitEvent(0)) try display.events(image, false, null, false);
            done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(12) } }) catch |err| switch (err) {
                error.Timeout => {},
                else => return err,
            };
        }
    }
    fn events(display: *Display, image: mem.Image, wait: bool, timer: ?Timer, redraw: bool) !void {
        const d = @import("draw.zig");
        var dirty = redraw;
        const win = &display.win;
        const v = &display.view;
        while (true) {
            if (dirty) {
                v.draw(display.screen, image);
                try win.present(display.screen);
                dirty = false;
            }
            if (timer) |t| {
                const elapsed = t.start.durationTo(Io.Timestamp.now(t.io, .awake)).toMilliseconds();
                if (elapsed >= t.delay or !try win.waitEvent(@intCast(t.delay - elapsed))) return;
            } else if (!wait and !try win.waitEvent(0)) return;
            switch (try win.event()) {
                .close => return error.ClosedPlot,
                .expose => try win.present(display.screen),
                .ignored => if (win.takeResize()) |size| {
                    const next = try mem.Image.init(image.a, d.Rect(0, 0, size.w, size.h), d.XRGB32);
                    display.screen.deinit();
                    display.screen = next;
                    v.fit(display.screen, image);
                    dirty = true;
                },
                .key => |k| {
                    switch (k) {
                        'q', 127, 4 => return error.ClosedPlot,
                        10, ' ', 'n' => return,
                        '+', '=' => v.factor = @min(512, v.factor * 2),
                        '-' => v.factor = @max(1, @divTrunc(v.factor, 2)),
                        '1' => v.* = .{},
                        'f', 27 => v.fit(display.screen, image),
                        else => continue,
                    }
                    dirty = true;
                },
                .mouse => |m| {
                    const p = d.Pt(m.x, m.y);
                    if (m.buttons & 7 != 0) {
                        if (v.last) |last| v.offset = d.addpt(v.offset, d.subpt(p, last));
                        v.last = p;
                        dirty = true;
                    } else v.last = null;
                },
            }
        }
    }
};
const Command = enum {
    a,
    bo,
    ca,
    cf,
    ci,
    cl,
    co,
    cs,
    de,
    di,
    ds,
    e,
    fi,
    fr,
    fs,
    g,
    id,
    in,
    li,
    ls,
    m,
    o,
    par,
    pe,
    pau,
    poi,
    pol,
    ra,
    re,
    rm,
    rv,
    sa,
    sb,
    sp,
    t,
    v,
    fn identify(s: Str) ?Command {
        inline for (comptime std.meta.fieldNames(Command)) |field| {
            if (s.len >= field.len and std.ascii.eqlIgnoreCase(s[0..field.len], field)) return @field(Command, field);
        }
        return null;
    }
    fn arity(op: Command) usize {
        return switch (op) {
            .a => 7,
            .par => 6,
            .bo, .fr, .li, .ra, .sb => 4,
            .ci, .di => 3,
            .m, .poi, .rm, .rv, .v => 2,
            .g => 1,
            else => 0,
        };
    }
};
fn color(text: Str) u32 {
    var parts = std.mem.splitScalar(u8, text, '/');
    while (parts.next()) |s| {
        if (s.len == 0) continue;
        switch (s[0]) {
            'k', 'z' => return 0x000000ff,
            'r' => return 0xff0000ff,
            'g' => return 0x00ff00ff,
            'b' => return 0x0000ffff,
            'c' => return 0x00ffffff,
            'm' => return 0xff00ffff,
            'y' => return 0xffff00ff,
            'w' => return 0xffffffff,
            'R' => return std.fmt.parseInt(u32, s[1..], 10) catch 0,
            '0'...'9' => return std.fmt.parseInt(u32, s, 0) catch 0,
            else => {},
        }
    }
    return 0xff;
}
fn diagnostic(comptime fmt: Str, args: anytype) error{PlotInput} {
    std.debug.print(fmt ++ "\n", args);
    return error.PlotInput;
}
const Input = struct {
    data: Str,
    line: usize = 1,
    previous: ?Command = null,
    more: bool = false,
    // Resume only the incomplete command after fetching another line.
    pending: Str = "",
    start_line: usize = 1,
    fn peek(in: *Input) u8 {
        return if (in.data.len == 0) 0 else in.data[0];
    }
    fn take(in: *Input) u8 {
        const ch = in.peek();
        if (ch == '\n') in.line += 1;
        if (in.data.len > 0) in.data = in.data[1..];
        return ch;
    }
    fn skip(in: *Input, chars: Str) void {
        while (in.data.len > 0 and std.mem.findScalar(u8, chars, in.peek()) != null) _ = in.take();
    }
    fn word(in: *Input) Str {
        const start = in.data;
        while (std.ascii.isAlphabetic(in.peek())) _ = in.take();
        return start[0 .. start.len - in.data.len];
    }
    fn string(in: *Input) Str {
        in.skip(" \t");
        const quote = in.peek();
        if (quote == '\'' or quote == '"') _ = in.take();
        const start = in.data;
        while (in.data.len != 0 and in.peek() != '\n') _ = in.take();
        var s = start[0 .. start.len - in.data.len];
        _ = in.take();
        if ((quote == '\'' or quote == '"') and s.len != 0 and s[s.len - 1] == quote) s = s[0 .. s.len - 1];
        return s;
    }
    // nextc counts the delimiter before putting it back in peekc.
    fn lookaheadLine(in: *Input) usize {
        return in.line + @as(usize, @intFromBool(in.peek() == '\n'));
    }
    fn number(in: *Input) !f64 {
        while (true) {
            in.skip(" \t\r\n");
            if (!separator(in.peek())) break;
            _ = in.take();
        }
        if (in.more and in.data.len == 0) return error.MoreInput;
        return in.scalar() catch diagnostic("line {d}: number expected", .{in.lookaheadLine()});
    }
    fn separator(ch: u8) bool {
        return std.ascii.isPunctuation(ch) and ch != '.' and ch != '+' and ch != '-';
    }
    fn scalar(in: *Input) !f64 {
        const start = in.data;
        if (in.peek() == '+' or in.peek() == '-') _ = in.take();
        const digits = in.data;
        in.skip("0123456789.");
        const mantissa = digits[0 .. digits.len - in.data.len];
        const dots = std.mem.countScalar(u8, mantissa, '.');
        if (dots > 1 or dots == mantissa.len) return error.BadNumber;
        if (in.peek() == 'E' or in.peek() == 'e') {
            _ = in.take();
            if (in.peek() == '+' or in.peek() == '-') _ = in.take();
            if (!std.ascii.isDigit(in.peek())) return error.BadNumber;
            in.skip("0123456789");
        }
        const n = std.fmt.parseFloat(f64, start[0 .. start.len - in.data.len]) catch return error.BadNumber;
        if (!std.math.isFinite(n)) return error.BadNumber;
        return n;
    }
};
fn spline(c: *Canvas, op: Command, p: []const XY) void {
    const last = p.len - 1;
    if (op == .pol or p.len < 3) {
        c.state.pos = p[0];
        for (p[1..]) |pt| c.vec(pt);
        return;
    }
    if (op == .cs) {
        c.parabola(p[last].midpoint(p[last - 1]), p[last].midpoint(p[0]), p[last]);
        c.parabola(p[last].midpoint(p[0]), p[0].midpoint(p[1]), p[0]);
    } else if (op == .fs or op == .ds) c.line(p[0], p[0].midpoint(p[1]));
    for (1..last) |i| c.parabola(p[i].midpoint(p[i - 1]), p[i].midpoint(p[i + 1]), p[i]);
    if (op == .ls or op == .ds) c.line(p[last - 1].midpoint(p[last]), p[last]);
}
fn polygons(c: *Canvas, op: Command, in: *Input) !void {
    var points: [4096]XY = undefined;
    var ends: [256]usize = undefined;
    var n: usize = 0;
    var groups: usize = 0;
    var start: usize = 0;
    in.skip(" \t");
    const braced = in.peek() == '{';
    var braces: usize = 0;
    var x: ?f64 = null;
    while (true) {
        in.skip(" \t\r");
        const ch = in.peek();
        if (ch == 0 and braces > 0 and in.more) return error.MoreInput;
        if (braced and ch == '{') {
            _ = in.take();
            braces += 1;
            continue;
        }
        if (ch == '\n' and braced) {
            _ = in.take();
            continue;
        }
        const closes = if (braced) ch == '}' else ch == '\n';
        if (closes or ch == 0 or std.ascii.isAlphabetic(ch)) {
            if (closes) _ = in.take();
            if (x != null) return diagnostic("line {d}: phase error", .{in.line});
            if (n > start) {
                if (groups == ends.len) return diagnostic("line {d}: out of polygons", .{in.line});
                ends[groups] = n;
                groups += 1;
                start = n;
            }
            if (!closes or !braced) break;
            braces -= 1;
            if (braces == 0) break;
            continue;
        }
        if (Input.separator(ch)) {
            _ = in.take();
            continue;
        }
        const value = in.scalar() catch return diagnostic("line {d}: expected number", .{in.lookaheadLine()});
        if (n == points.len) return diagnostic("line {d}: out of space", .{in.lookaheadLine()});
        if (x) |first| {
            points[n] = .{ .x = first, .y = value };
            n += 1;
            x = null;
        } else x = value;
    }
    // Wait for every control group before drawing. An incomplete input
    // record may be retried when the next line arrives.
    if (op == .fi) return c.plotFill(points[0..n], ends[0..groups]);
    start = 0;
    for (ends[0..groups]) |end| {
        spline(c, op, points[start..end]);
        start = end;
    }
}
const Interpreter = struct {
    io: Io,
    arena: std.mem.Allocator,
    c: *Canvas,
    display: ?*Display = null,
    out: ?*Io.Writer = null,
    buffered: bool = false,
    wait_stdin: bool = false,
    defs: std.StringHashMapUnmanaged(Str) = .empty,
    stack: [8]canvas.State = undefined,
    sp: usize = 0,
    fn erase(self: *Interpreter, pause: bool) !void {
        if (self.display) |display| {
            if (pause or self.buffered) try display.show(self.c, pause);
        } else if (pause) {
            if (self.out) |out| {
                try mem.writememimage(self.c.image, out);
                try out.flush();
            }
            if (self.wait_stdin and try Io.File.stdin().isTty(self.io)) {
                var buf: [1]u8 = undefined;
                while ((Io.File.stdin().readStreaming(self.io, &.{&buf}) catch 0) > 0 and buf[0] != '\n') {}
            }
        }
        self.c.image.fill(self.c.state.bg);
    }
    fn numeric(self: *Interpreter, op: Command, x: [7]f64) void {
        const c = self.c;
        const state = &c.state;
        const a = XY{ .x = x[0], .y = x[1] };
        const b = XY{ .x = x[2], .y = x[3] };
        const h = XY{ .x = x[4], .y = x[5] };
        switch (op) {
            .a => c.arc(a, b, h, x[6] < 0),
            .par => c.parabola(a, b, h),
            .bo, .sb => c.box(a, b, op == .sb),
            .ci, .di => c.circle(a, x[2], op == .di),
            .li => c.line(a, b),
            .fr => c.frame(a, b),
            .ra => state.range(a, b),
            .m => state.pos = a,
            .rm => state.pos = state.pos.add(a),
            .rv => c.vec(state.pos.add(a)),
            .v => c.vec(a),
            .poi => c.line(a, a),
            .g => state.grade = @max(0.01, x[0]),
            else => unreachable,
        }
    }
    fn file(self: *Interpreter, path: Str, scale: f64, depth: usize) anyerror!bool {
        if (depth >= 50) return error.InputStackOverflow;
        const f = Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| {
            if (err == error.Canceled) return err;
            std.debug.print("{s}: {s}\n", .{ path, @import("metadata.zig").errorText(err) });
            if (depth != 0) return error.PlotInput;
            std.debug.print("Cannot find file {s}\n", .{path});
            return false;
        };
        defer f.close(self.io);
        var buffer: [4096]u8 = undefined;
        var reader = f.readerStreaming(self.io, &buffer);
        try self.stream(&reader.interface, scale, depth);
        return true;
    }
    fn readRecord(io: Io, reader: *Io.Reader, dst: *Io.Writer, done: *Io.Event) !void {
        defer done.set(io);
        _ = try reader.streamDelimiterEnding(dst, '\n');
    }
    fn read(self: *Interpreter, reader: *Io.Reader, dst: *Io.Writer) !void {
        if (self.display) |display| {
            // A complete buffered record needs no task or window wait.
            if (std.mem.findScalar(u8, reader.buffered(), '\n') == null) {
                if (!self.buffered) try display.show(self.c, false);
                var done: Io.Event = .unset;
                var task = try self.io.concurrent(readRecord, .{ self.io, reader, dst, &done });
                errdefer task.cancel(self.io) catch {};
                try display.pending(self.io, self.c, &done);
                return task.await(self.io);
            }
        }
        _ = try reader.streamDelimiterEnding(dst, '\n');
    }
    fn acceptTask(io: Io, listener: *Io.net.Server, done: *Io.Event) !Io.net.Stream {
        defer done.set(io);
        return listener.accept(io);
    }
    fn accept(self: *Interpreter, listener: *Io.net.Server) !Io.net.Stream {
        const display = self.display orelse return listener.accept(self.io);
        var done: Io.Event = .unset;
        var task = try self.io.concurrent(acceptTask, .{ self.io, listener, &done });
        display.pending(self.io, self.c, &done) catch |err| {
            if (task.cancel(self.io)) |conn| conn.close(self.io) else |_| {}
            return err;
        };
        return task.await(self.io);
    }
    fn stream(self: *Interpreter, reader: *Io.Reader, scale: f64, depth: usize) anyerror!void {
        var record = Io.Writer.Allocating.init(self.c.image.a);
        defer record.deinit();
        var in = Input{ .data = "" };
        while (true) {
            try self.read(reader, &record.writer);
            in.more = reader.bufferedLen() != 0;
            if (in.more) {
                reader.toss(1);
                try record.writer.writeByte('\n');
            }
            in.data = record.written();
            self.execute(&in, scale, depth) catch |err| {
                if (err != error.MoreInput) return err;
                std.mem.copyForwards(u8, record.written()[0..in.pending.len], in.pending);
                record.shrinkRetainingCapacity(in.pending.len);
                in.line = in.start_line;
                continue;
            };
            if (!in.more) break;
            record.clearRetainingCapacity();
        }
    }
    fn process(self: *Interpreter, data: Str, scale: f64, depth: usize) anyerror!void {
        var in = Input{ .data = data };
        try self.execute(&in, scale, depth);
    }
    fn execute(self: *Interpreter, in: *Input, scale: f64, depth: usize) anyerror!void {
        if (depth >= 50) return error.InputStackOverflow;
        const c = self.c;
        while (true) {
            in.skip(" \r\n\t");
            if (in.peek() == 0) break;
            if (in.peek() == ':') {
                _ = in.string();
                continue;
            }
            in.pending = in.data;
            in.start_line = in.line;
            while (in.data.len > 1 and in.peek() == '.' and !std.ascii.isDigit(in.data[1])) _ = in.take();
            if (in.peek() == '\n') continue;
            const word = in.word();
            if (word.len != 0) in.previous = Command.identify(word) orelse {
                var buf: [8192]u8 = undefined;
                const name = std.ascii.lowerString(&buf, word[0..@min(buf.len, word.len)]);
                return diagnostic("line {d}, {s} unknown", .{ in.lookaheadLine(), name });
            };
            const op = in.previous orelse return diagnostic("line {d}, no command!", .{in.line});
            const n = op.arity();
            if (n != 0) {
                var x: [7]f64 = @splat(0);
                for (x[0..n]) |*v| v.* = scale * (try in.number());
                self.numeric(op, x);
                continue;
            }
            in.previous = null;
            switch (op) {
                .fi, .pol, .cs, .ds, .fs, .ls, .sp => {
                    in.previous = op;
                    try polygons(c, op, in);
                },
                .de => {
                    in.skip(" \t");
                    const name = in.word();
                    if (name.len == 0) return diagnostic("no name with define", .{});
                    in.skip(" \r\t\n");
                    if (in.more and in.data.len == 0) return error.MoreInput;
                    if (in.take() != '{') return error.BadDefinition;
                    // The definition header consumes its newline. The body
                    // is stashed as bytes without advancing the caller's
                    // line count, and starts on line one when called.
                    if (in.peek() == '\n') _ = in.take();
                    const caller_line = in.line;
                    var level: usize = 1;
                    const start = in.data;
                    while (level > 0) switch (in.take()) {
                        '{' => level += 1,
                        '}' => level -= 1,
                        0 => return if (in.more) error.MoreInput else error.BadDefinition,
                        else => {},
                    };
                    in.line = caller_line;
                    const body = start[0 .. start.len - in.data.len - 1];
                    // call searches the object table in insertion order.
                    if (self.defs.contains(name)) continue;
                    // A stream reuses its record buffer after each command.
                    try self.defs.put(self.arena, try self.arena.dupe(u8, name), try self.arena.dupe(u8, body));
                },
                else => {
                    const arg = in.string();
                    switch (op) {
                        .ca => {
                            var args = Input{ .data = arg };
                            const name = args.word();
                            const body = self.defs.get(name) orelse return diagnostic("object {s} not defined", .{name});
                            args.skip(" ,\t\r");
                            const factor = if (args.data.len == 0) 1 else @import("atof.zig").atof(args.data);
                            if (!std.math.isFinite(factor)) return error.BadNumber;
                            try self.process(body, scale * factor, depth + 1);
                        },
                        .in => _ = try self.file(arg, scale, depth + 1),
                        .cf => c.state.bg = color(arg),
                        .co => c.state.fg = color(arg),
                        .t => try c.text(arg),
                        .o => c.state = c.base,
                        .e => try self.erase(false),
                        .sa => {
                            if (self.sp >= self.stack.len) return error.SaveOverflow;
                            self.stack[self.sp] = c.state;
                            self.sp += 1;
                        },
                        .re => {
                            if (self.sp == 0) return error.RestoreUnderflow;
                            self.sp -= 1;
                            c.state = self.stack[self.sp];
                        },
                        .pau => try self.erase(true),
                        .pe, .id, .cl => {},
                        else => unreachable,
                    }
                },
            }
        }
    }
};
/// Display a sequence of independent plot programs, one frame at a time.
/// Offscreen consumers receive the compressed images without the timer.
pub fn series(io: Io, a: std.mem.Allocator, env: *const Env, out: *Io.Writer, source: anytype, delay: i32) !void {
    var c = try Canvas.init(a, 896, 768);
    defer c.deinit();
    try c.loadUnicode(io);
    var display: Display = undefined;
    const graphical = viewer.enabled(env);
    if (graphical) try display.open(io, a, env, &c);
    defer if (graphical) display.close();
    while (true) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var commands = Io.Writer.Allocating.init(arena.allocator());
        if (!try source.next(&commands.writer)) return;
        var interpreter = Interpreter{ .io = io, .arena = arena.allocator(), .c = &c };
        try interpreter.process(commands.written(), 1, 0);
        if (graphical) {
            display.showTimed(&c, true, .{ .io = io, .start = Io.Timestamp.now(io, .awake), .delay = delay }) catch |err| {
                if (err == error.ClosedPlot) return;
                return err;
            };
        } else {
            try mem.writememimage(c.image, out);
            try out.flush();
        }
    }
}
fn dimensions(s: Str) ![2]i32 {
    var nums = std.mem.tokenizeAny(u8, s, "xX, ");
    var x: [4]i32 = undefined;
    for (&x, 0..) |*v, i| {
        const token = nums.next() orelse return if (i == 2) [2]i32{ x[0], x[1] } else error.InvalidSize;
        v.* = try std.fmt.parseInt(u16, token, 10);
    }
    return .{ x[2] - x[0], x[3] - x[1] };
}
pub fn run(io: Io, gpa: std.mem.Allocator, user: Str, env: *const Env, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    return interpret(io, gpa, user, env, args, out) catch |err| switch (err) {
        error.ClosedPlot => 0,
        error.PlotInput => 1,
        error.InputStackOverflow => {
            std.debug.print("input stack overflow\n", .{});
            return 1;
        },
        else => return err,
    };
}
fn interpret(io: Io, gpa: std.mem.Allocator, user: Str, env: *const Env, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var size = [2]i32{ 512, 512 };
    var server = false;
    var buffered = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') continue;
        const value = try option(args, &i);
        switch (arg[1]) {
            'W' => size = try dimensions(value),
            's' => server = true,
            'd' => buffered = true,
            else => {},
        }
    }
    var c = try Canvas.init(gpa, size[0], size[1]);
    defer c.deinit();
    try c.loadUnicode(io);
    var display: Display = undefined;
    var interpreter = Interpreter{ .io = io, .arena = arena.allocator(), .c = &c, .out = out, .buffered = buffered, .wait_stdin = true };
    if (viewer.enabled(env)) {
        try display.open(io, gpa, env, &c);
        interpreter.display = &display;
    }
    defer if (interpreter.display) |v| v.close();
    if (interpreter.display) |v| {
        if (buffered) v.front = try mem.Image.init(gpa, c.image.r, c.image.chan);
        try v.show(&c, false);
    }
    var files = false;
    i = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len != 0 and arg[0] == '-') {
            if (arg.len == 1) return diagnostic(" not allowed as argument", .{});
            const value = try option(args, &i);
            switch (arg[1]) {
                'c' => c.state.fg = color(value),
                'f' => c.state.bg = color(value),
                'e' => try interpreter.erase(false),
                'w' => try interpreter.erase(true),
                'g' => c.state.grade = @max(0.01, try std.fmt.parseFloat(f64, value)),
                'T', 'D', 'd', 'o', 'C', 'p', 'W', 's' => {},
                else => return diagnostic("{s} not allowed as argument", .{arg[1..]}),
            }
        } else {
            // The final file operand controls the fallback to stdin.
            files = try interpreter.file(arg, 1, 0);
        }
    }
    if (!files) {
        var buf: [4096]u8 = undefined;
        if (server) {
            var srv = try @import("post9p.zig").listenSocket(io, gpa, user, env, "plot");
            defer srv.deinit(io);
            const stream = try interpreter.accept(&srv.listener);
            defer stream.close(io);
            var input = stream.reader(io, &buf);
            try interpreter.stream(&input.interface, 1, 0);
        } else {
            var input = Io.File.stdin().readerStreaming(io, &buf);
            try interpreter.stream(&input.interface, 1, 0);
        }
    }
    if (interpreter.display) |v| try v.show(&c, true) else try mem.writememimage(c.image, out);
    return 0;
}
fn option(args: []const [:0]const u8, i: *usize) !Str {
    const arg = args[i.*];
    if (arg.len > 2 or std.mem.findScalar(u8, "cfgpW", arg[1]) == null) return arg[2..];
    i.* += 1;
    if (i.* == args.len) return error.Usage;
    return args[i.*];
}
test "plot frame, color stack, repeated vec, macros, text and fill holes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try Canvas.init(std.testing.allocator, 109, 109);
    defer c.deinit();
    var plot = Interpreter{ .io = std.testing.io, .arena = arena.allocator(), .c = &c };
    try plot.process("open\nrange 0 0 100 100\nsa\nco r\nfill {{10 10 90 10 90 90 10 90}{30 30 70 30 70 70 30 70}}\nre\ndefine zig {\nmove 0 0 vec 10 0 10 10\n}\ncall zig,2\n", 1, 0);
    try std.testing.expectEqual(0xff0000ff, c.image.pixel(.{ .x = 18, .y = 18 }));
    try std.testing.expectEqual(0xffffffff, c.image.pixel(.{ .x = 54, .y = 54 }));
    try std.testing.expectEqual(0x000000ff, c.image.pixel(.{ .x = 24, .y = 96 }));
    try plot.process("move 50 50\ntext \\Chello\n", 1, 0);
    try std.testing.expectEqual(50, c.state.pos.x);
}

test "plot shapes survive native image compression" {
    const gpa = std.testing.allocator;
    var c = try Canvas.init(gpa, 209, 109);
    defer c.deinit();
    var plot = Interpreter{ .io = std.testing.io, .arena = gpa, .c = &c };
    try plot.process("o\nra 0 0 100 100\nco green\nci 50 50 30\nco red\ndi 50 50 10\nco blue\nline -1000000 3 1000000 3\ncspline 0 0 20 0 20 20 0 20\n", 1, 0);
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try mem.writememimage(c.image, &out.writer);
    var input = Io.Reader.fixed(out.written());
    var result = try mem.readmemimage(gpa, &input);
    defer result.deinit();
    const pt = @import("draw.zig").Pt;
    try std.testing.expectEqual(0xff0000ff, result.rgba(pt(104, 54)));
    try std.testing.expectEqual(0x00ff00ff, result.rgba(pt(134, 54)));
    try std.testing.expectEqual(0x0000ffff, result.rgba(pt(4, 101)));
}

test "pause emits a frame, erases and uses Unicode glyphs for plot labels" {
    const t = std.testing;
    var c = try Canvas.init(t.allocator, 80, 80);
    defer c.deinit();
    c.unicode = try Font.open(t.io, t.allocator, "src/font/fixed/unicode.6x10.font");
    var frames = Io.Writer.Allocating.init(t.allocator);
    defer frames.deinit();
    var plot = Interpreter{ .io = t.io, .arena = t.allocator, .c = &c, .out = &frames.writer };
    try plot.process("move .5 .5\ntext \\Cλ\n", 1, 0);
    const glyph = try t.allocator.dupe(u8, c.image.data);
    defer t.allocator.free(glyph);
    c.image.fill(c.state.bg);
    try plot.process("text \\C?\n", 1, 0);
    try t.expect(!std.mem.eql(u8, glyph, c.image.data));
    try plot.process("pause\n", 1, 0);
    try t.expect(std.mem.allEqual(u8, c.image.data, 255));
    try t.expect(std.mem.startsWith(u8, frames.written(), "compressed\n"));
}

test "streamed plot retries only partial commands and keeps macro bodies" {
    const t = std.testing;
    const data = "o\nra 0 0 100 100\ndefine diag\n{\nm 2 2 v 70 70\n}\nsa\nm 20\n40 v 50 60\n70 80\nfill {{10 10 90 10\n90 90 10 90}\n{30 30 70 30 70 70 30 70}}\ncall diag\nre";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var a = try Canvas.init(t.allocator, 96, 96);
    defer a.deinit();
    var b = try Canvas.init(t.allocator, 96, 96);
    defer b.deinit();
    var whole = Interpreter{ .io = t.io, .arena = arena.allocator(), .c = &a };
    var streamed = Interpreter{ .io = t.io, .arena = arena.allocator(), .c = &b };
    try whole.process(data, 1, 0);
    var in = Io.Reader.fixed(data);
    try streamed.stream(&in, 1, 0);
    try t.expectEqual(whole.sp, streamed.sp);
    try t.expectEqualSlices(u8, a.image.data, b.image.data);
}

test "plot repeats polygon commands and accepts punctuation between coordinates" {
    const t = std.testing;
    var a = try Canvas.init(t.allocator, 96, 96);
    defer a.deinit();
    var b = try Canvas.init(t.allocator, 96, 96);
    defer b.deinit();
    var explicit = Interpreter{ .io = t.io, .arena = t.allocator, .c = &a };
    var repeated = Interpreter{ .io = t.io, .arena = t.allocator, .c = &b };
    try explicit.process("ra 0 0 10 10\npol 1 2 4 5\npol 6 8 3 4\n", 1, 0);
    var input = Io.Reader.fixed("ra 0/0/10/10\npol (1,2);(4,5)\n[6,8] [3,4]\n");
    try repeated.stream(&input, 1, 0);
    try t.expectEqualSlices(u8, a.image.data, b.image.data);
}

test "plot fill walks descending edges from the top and excludes right endpoints" {
    const t = std.testing;
    var c = try Canvas.init(t.allocator, 32, 32);
    defer c.deinit();
    var plot = Interpreter{ .io = t.io, .arena = t.allocator, .c = &c };
    try plot.process("ra 0 0 23 23\nfill 0 0 23 0 10 10\n", 1, 0);
    // The two edges meet at the top, then diverge by one pixel each.
    const pt = @import("draw.zig").Pt;
    try t.expectEqual(c.state.bg, c.image.pixel(pt(14, 17)));
    try t.expectEqual(c.state.fg, c.image.pixel(pt(13, 18)));
    try t.expectEqual(c.state.fg, c.image.pixel(pt(14, 18)));
    try t.expectEqual(c.state.bg, c.image.pixel(pt(15, 18)));
    try plot.process("fill -10 -10 40 -10 40 40 -10 40\n", 1, 0);
    try t.expectEqual(c.state.fg, c.image.pixel(pt(0, 0)));
    try t.expectEqual(c.state.fg, c.image.pixel(pt(31, 31)));
}
