// Offline Plan 9 db command interpreter. No process or write backend.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Image = @import("dbimage.zig").Image;
const Input = struct {
    rest: Str,
    fn peek(p: Input) u8 {
        return if (p.rest.len != 0) p.rest[0] else 0;
    }
    fn take(p: *Input) u8 {
        const c = p.peek();
        if (p.rest.len != 0) p.rest = p.rest[1..];
        return c;
    }
    fn space(p: *Input) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
    }
    fn accept(p: *Input, c: u8) bool {
        if (c != p.peek()) return false;
        _ = p.take();
        return true;
    }
    fn number(p: *Input) !u64 {
        var base: u8 = if (p.accept('#')) 16 else 10;
        const start = p.rest;
        if (p.accept('0')) {
            switch (std.ascii.toLower(p.peek())) {
                'x' => base = 16,
                'o' => base = 8,
                't' => base = 10,
                else => if (base != 16) {
                    base = 8;
                },
            }
            if (std.mem.findScalar(u8, "xXoOtT", p.peek()) != null) _ = p.take();
        }
        var v: u64 = 0;
        while (std.fmt.charToDigit(p.peek(), base)) |digit| {
            _ = p.take();
            v = v *% base +% digit;
        } else |_| {}
        if (p.accept('.')) {
            while (std.ascii.isDigit(p.peek())) _ = p.take();
            const f = std.fmt.parseFloat(f32, start[0 .. start.len - p.rest.len]) catch return error.BadNumber;
            return @as(u32, @bitCast(f));
        }
        if (start.len == p.rest.len) return error.BadNumber;
        return v;
    }
    fn text(p: *Input) Str {
        const start = p.rest;
        while (p.peek() != 0 and p.peek() != '"') _ = p.take();
        const value = start[0 .. start.len - p.rest.len];
        _ = p.accept('"');
        return value;
    }
    fn format(p: *Input) Str {
        const start = p.rest;
        while (p.peek() != 0 and p.peek() != ';') {
            if (p.take() == '"') _ = p.text();
        }
        return start[0 .. start.len - p.rest.len];
    }
};

// DWARF sections point into the immutable image. Keep the line tables
// in the session arena and free each rendered path after the command.
const Lines = struct {
    allocator: Alloc,
    dwarf: std.debug.Dwarf = .{},
    tried: bool = false,
    ready: bool = false,

    fn lookup(d: *Lines, image: Image, at: u64) ?std.debug.SourceLocation {
        if (!d.tried) {
            d.tried = true;
            if (!image.elf) return null;
            _ = (@import("mach.zig").sections(image.data, &d.dwarf, null) catch return null) orelse return null;
            if (d.dwarf.section(.debug_info) == null or d.dwarf.section(.debug_abbrev) == null or d.dwarf.section(.debug_line) == null) return null;
            d.dwarf.open(d.allocator, image.order) catch return null;
            d.ready = true;
        }
        if (!d.ready) return null;
        const unit = d.dwarf.findCompileUnit(image.order, at) catch return null;
        return d.dwarf.getLineNumberInfo(d.allocator, d.allocator, image.order, unit, at) catch null;
    }
};

const Session = struct {
    out: *Io.Writer,
    image: Image = .{},
    data_map: Image = .{},
    lines: ?Lines = null,
    dot: u64 = 0,
    ditto: u64 = 0,
    inc: i64 = 0,
    last: u8 = '=',
    width: u64 = 80,
    col: usize = 0,
    saved: [2][4096]u8 = undefined,
    lengths: [2]usize = .{ 0, 0 },
    fault: u64 = 0,

    fn emit(s: *Session, bytes: Str) !void {
        try s.out.writeAll(bytes);
        for (bytes) |c| {
            if (c == '\n') s.col = 0 else if (c & 0xc0 != 0x80) {
                s.col += 1;
            }
        }
    }
    fn end(s: *Session) !void {
        if (s.col != 0) try s.emit("\n");
    }
    fn value(s: *Session, v: u64, base: u8, width: usize, signed: bool) !void {
        var buf: [64]u8 = undefined;
        const text = if (v == 0) "0" else switch (base) {
            8 => try std.fmt.bufPrint(&buf, "0{o}", .{v}),
            16 => try std.fmt.bufPrint(&buf, "0x{x}", .{v}),
            else => if (signed) try std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @bitCast(v))}) else try std.fmt.bufPrint(&buf, "{d}", .{v}),
        };
        try s.emit(text);
        try s.pad(width -| text.len);
    }
    fn pad(s: *Session, n: usize) !void {
        try s.out.splatByteAll(' ', n);
        s.col += n;
    }
    fn tab(s: *Session, n: usize) !void {
        try s.pad(n -| 1);
        try s.emit("\t");
    }
    fn address(s: *Session, v: u64) !void {
        if (s.image.nameAt(v)) |sym| {
            try s.emit(sym.name);
            if (v != sym.address) {
                try s.emit("+");
                try s.value(v - sym.address, 16, 0, false);
            }
            return;
        }
        try s.value(v, 16, 0, false);
    }
    fn read(s: *Session, cmd: u8, at: u64, n: usize) !u64 {
        s.fault = at;
        return if (cmd == '/' or cmd == '*') s.data_map.read(at, n) else s.image.read(at, n);
    }
    fn offset(v: u64, n: i64) !u64 {
        return if (n < 0) std.math.sub(u64, v, @abs(n)) catch error.Wrap else std.math.add(u64, v, @intCast(n)) catch error.Wrap;
    }
    fn term(s: *Session, p: *Input, depth: usize) anyerror!?u64 {
        if (depth > 128) return error.TooDeep;
        const c = p.peek();
        switch (c) {
            '0'...'9', '#' => return try p.number(),
            '(', '-', '~', '*', '@' => {
                _ = p.take();
                if (c == '(') {
                    const v = try s.expression(p, depth + 1) orelse return error.Expected;
                    if (!p.accept(')')) return error.Close;
                    return v;
                }
                const v = try s.term(p, depth + 1) orelse return error.Expected;
                return switch (c) {
                    '-' => 0 -% v,
                    '~' => ~v,
                    else => try s.read(c, v, 4),
                };
            },
            '.', '"', '+', '^' => {
                _ = p.take();
                return switch (c) {
                    '.' => s.dot,
                    '"' => s.ditto,
                    else => try offset(s.dot, if (c == '+') s.inc else -%s.inc),
                };
            },
            '\'' => {
                _ = p.take();
                if (p.peek() == 0) return error.Expected;
                const len = std.unicode.utf8ByteSequenceLength(p.peek()) catch return error.Expected;
                if (len > p.rest.len) return error.Expected;
                const chr = std.unicode.utf8Decode(p.rest[0..len]) catch return error.Expected;
                p.rest = p.rest[len..];
                while (p.peek() != 0 and !p.accept('\'')) _ = p.take();
                return chr;
            },
            'a'...'z', 'A'...'Z', '_', 128...255 => {
                const start = p.rest;
                while (std.ascii.isAlphanumeric(p.peek()) or p.peek() == '_' or p.peek() > 127) _ = p.take();
                return s.image.symbol(start[0 .. start.len - p.rest.len]) orelse error.Symbol;
            },
            else => return null,
        }
    }
    fn expression(s: *Session, p: *Input, depth: usize) anyerror!?u64 {
        p.space();
        var v = try s.term(p, depth) orelse return null;
        // db has no binary operator precedence.
        while (std.mem.findScalar(u8, "+-#*%&|", p.peek()) != null) {
            const op = p.take();
            const y = try s.term(p, depth) orelse return error.Expected;
            const a: i64 = @bitCast(v);
            const b: i64 = @bitCast(y);
            v = switch (op) {
                '+' => v +% y,
                '-' => v -% y,
                '*' => v *% y,
                '&' => v & y,
                '|' => v | y,
                '%' => if (b == 0) @intFromBool(a != 0) else if (b == -1) 0 -% v else @bitCast(@divTrunc(a, b)),
                '#' => blk: {
                    if (b == 0) return error.BadNumber;
                    if (b == -1) break :blk v;
                    const r = @rem(a, b);
                    break :blk if (r == 0) v else @bitCast(a -% r +% b);
                },
                else => unreachable,
            };
        }
        if (depth == 0 and p.peek() == ')') return error.Paren;
        return v;
    }
    fn byte(s: *Session, ch: u8, esc: bool) !void {
        if (esc and (ch < 32 or ch >= 127)) {
            var b: [4]u8 = undefined;
            try s.emit(try std.fmt.bufPrint(&b, "\\x{x:0>2}", .{ch}));
        } else try s.emit(&.{ch});
    }
    fn rune(s: *Session, r: u16) !void {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(r, &b) catch return s.emit("�");
        try s.emit(b[0..n]);
    }
    fn floating(s: *Session, bits: u64, wide: bool) !void {
        const sign: u64 = if (wide) 1 << 63 else 1 << 31;
        const fraction: u64 = if (wide) (1 << 52) - 1 else (1 << 23) - 1;
        const mag = bits & (sign - 1);
        const exponent = mag & ~fraction;
        const mantissa = mag & fraction;
        var buf: [600]u8 = undefined;
        try s.emit(if (bits & sign == 0) " " else "-");
        if (mag == 0) try s.emit("0.") else if (exponent == 0 or exponent == sign - 1 - fraction) {
            if (mantissa == 0) try s.emit("Inf") else {
                try s.emit(if (exponent == 0) "DeN(" else "NaN(");
                if (wide) try s.emit(try std.fmt.bufPrint(&buf, "{x:0>16})", .{mantissa})) else try s.emit(try std.fmt.bufPrint(&buf, "{x:0>8})", .{mantissa}));
            }
        } else {
            const v: f64 = if (wide) @bitCast(mag) else @floatCast(@as(f32, @bitCast(@as(u32, @truncate(mag)))));
            const fmt = @import("floatfmt.zig").Format{ .precision = if (wide) 18 else 9 };
            try s.emit(try fmt.render(&buf, v));
        }
        try s.emit("\n");
    }
    fn unit(s: *Session, cmd: u8, c: u8, first: bool, text: Str, count: usize) !i64 {
        const literal = cmd == '=';
        if ((first and !literal and c != 'A') or c == 'a') {
            try s.address(s.dot);
            try s.emit(if (cmd == '?') "?" else "/");
            try s.tab(16);
        }
        if (s.col == 0 and c != 'A' and c != 'a') try s.emit("\t\t");
        switch (c) {
            ' ', '\t', 'a' => {},
            'A' => {
                try s.value(s.dot, 16, 0, false);
                try s.tab(10);
            },
            'n', 'N' => try s.emit("\n"),
            't', 'T' => try s.tab(count),
            '"' => try s.emit(text),
            'z' => {
                if (s.image.nameAt(s.dot)) |sym| {
                    if (std.ascii.toLower(sym.kind) == 't') {
                        try s.emit(sym.name);
                        try s.emit("() ");
                    }
                }
                if (s.lines) |*d| {
                    if (d.lookup(s.image, s.dot)) |loc| {
                        defer d.allocator.free(loc.file_name);
                        try s.emit(loc.file_name);
                        try s.emit(":");
                        try s.value(loc.line, 10, 0, false);
                    }
                }
                try s.emit("\n");
            },
            'f', 'F' => {
                const n: usize = if (c == 'f') 4 else 8;
                try s.floating(if (literal) s.dot else try s.read(cmd, s.dot, n), c == 'F');
                return @intCast(n);
            },
            'S', 's', 'R' => {
                var i: u64 = 0;
                const bytes: usize = if (c == 'R') 2 else 1;
                while (!literal or i < 4) : (i += bytes) {
                    const v: u16 = @truncate(if (literal) s.dot >> @intCast(i * 8) else try s.read(cmd, s.dot +% i, bytes));
                    if ((if (c == 'R') v else v & 255) == 0 and (!literal or c == 's')) break;
                    if (c == 'R') try s.rune(v) else try s.byte(@truncate(v), c == 'S');
                    if (s.col >= s.width) try s.end();
                }
                return if (literal) 4 else @intCast(i + bytes);
            },
            else => {
                const n: usize = switch (c) {
                    'b', 'B', 'c', 'C' => 1,
                    'd', 'u', 'o', 'q', 'x', 'r' => 2,
                    'D', 'U', 'O', 'Q', 'X', 'p' => 4,
                    'Z', 'V', 'Y' => 8,
                    else => return error.Modifier,
                };
                const v = if (literal) s.dot & (@as(u64, std.math.maxInt(u64)) >> @intCast(64 - 8 * n)) else try s.read(cmd, s.dot, n);
                switch (c) {
                    'c', 'C' => try s.byte(@truncate(v), c == 'C'),
                    'r' => try s.rune(@truncate(v)),
                    'p' => {
                        try s.address(v);
                        try s.tab(16);
                        return s.image.ptr_size;
                    },
                    else => {
                        const base: u8 = switch (c) {
                            'b', 'B', 'X', 'x', 'Y' => 16,
                            'o', 'O', 'q', 'Q' => 8,
                            else => 10,
                        };
                        try s.value(v, base, if (n <= 2) 8 else if (n == 4) 16 else 20, c == 'V');
                    },
                }
                return @intCast(n);
            },
        }
        return 0;
    }
    fn scan(s: *Session, cmd: u8, fmt: Str, reps: u64) !void {
        var first = true;
        var left = reps;
        while (left != 0) : (left -= 1) {
            const start = s.dot;
            var input = Input{ .rest = fmt };
            while (input.peek() != 0) {
                const n = std.mem.indexOfNone(u8, input.rest, "0123456789") orelse break;
                const count = if (n == 0) 1 else std.fmt.parseInt(u32, input.rest[0..n], 10) catch return error.BadNumber;
                input.rest = input.rest[n..];
                const c = input.take();
                if (c == '+' or c == '-' or c == '^') {
                    const change: i64 = switch (c) {
                        '+' => count,
                        '-' => -@as(i64, count),
                        else => std.math.mul(i64, -%s.inc, count) catch return error.Wrap,
                    };
                    s.dot = try offset(s.dot, change);
                    continue;
                }
                const text = if (c == '"') input.text() else "";
                const times = if (c == 't' or c == 'T') 1 else count;
                for (0..times) |_| {
                    s.inc = try s.unit(cmd, c, first, text, count);
                    first = false;
                    if (cmd != '=') s.dot = try offset(s.dot, s.inc);
                    if (s.col >= s.width) try s.end();
                }
            }
            s.inc = @bitCast(s.dot -% start);
            if (left == 1) s.dot = start;
        }
    }
    fn command(s: *Session, p: *Input, default: u8) !bool {
        const addr = try s.expression(p, 0);
        if (addr) |v| {
            s.dot = v;
            s.ditto = v;
        }
        p.space();
        const count = if (p.accept(',')) try s.expression(p, 0) orelse return error.Expected else 1;
        p.space();
        const cmd = if (p.peek() == 0 or p.peek() == ';') blk: {
            if (addr == null) s.dot = try offset(s.dot, s.inc);
            break :blk default;
        } else p.take();
        p.space();
        switch (cmd) {
            '=', '/', '?' => {
                s.last = cmd;
                if (std.mem.findScalar(u8, "mwlWL", p.peek()) != null) {
                    if (cmd == '=') return error.Eq;
                    const op = p.take();
                    if (op == 'w' or op == 'W') return error.ReadOnly;
                    if (op == 'm') {
                        p.space();
                        const name = p.rest;
                        while (std.ascii.isAlphanumeric(p.peek()) or p.peek() == '_') _ = p.take();
                        const kind = name[0 .. name.len - p.rest.len];
                        const image = if (cmd == '?') s.image else s.data_map;
                        const seg = image.segment(kind) orelse return error.Map;
                        // db updates each field as it reads it. An omitted
                        // trailing argument leaves earlier changes visible.
                        seg.base = try s.expression(p, 0) orelse return error.MapBase;
                        const end_at = try s.expression(p, 0) orelse return error.MapEnd;
                        if (end_at < seg.base) return error.MapEnd;
                        seg.size = end_at - seg.base;
                        seg.offset = try s.expression(p, 0) orelse return error.MapOffset;
                        return false;
                    }
                    s.inc = if (op == 'l') 2 else 4;
                    const want = try s.expression(p, 0) orelse return error.Expected;
                    const mask = try s.expression(p, 0) orelse std.math.maxInt(u64);
                    var loc = s.dot;
                    while ((try s.read(cmd, loc, @intCast(s.inc))) & mask != want) loc = try offset(loc, s.inc);
                    s.dot = loc;
                    try s.address(loc);
                    return false;
                }
                const index: usize = @intFromBool(cmd != '=');
                const format = p.format();
                if (format.len > 0) {
                    if (format.len > s.saved[index].len) return error.TooLong;
                    @memcpy(s.saved[index][0..format.len], format);
                    s.lengths[index] = format.len;
                }
                const fmt = s.saved[index][0..s.lengths[index]];
                try s.scan(cmd, if (fmt.len > 0) fmt else if (index == 0) "z" else "zMi", count);
            },
            '$' => switch (p.take()) {
                'q', 'Q' => return true,
                'w' => s.width = addr orelse 80,
                's' => {},
                'S' => try s.image.list(s.out),
                'm' => try s.image.maps(s.data_map, s.out),
                'e' => for (s.image.symbols) |sym| {
                    if (std.ascii.toLower(sym.kind) == 't') continue;
                    const v = s.data_map.read(sym.address, 4) catch continue;
                    try s.emit(sym.name);
                    try s.emit("/");
                    try s.tab(12);
                    try s.value(v, 16, 0, false);
                    try s.end();
                },
                'b', 'B' => {},
                0, '?' => try s.emit("no process\nregisters not mapped\n"),
                'r', 'R' => try s.emit("registers not mapped\n"),
                else => return error.Dollar,
            },
            else => return error.Command,
        }
        return false;
    }
    fn line(s: *Session, src: Str) !bool {
        var p = Input{ .rest = src };
        const default = s.last;
        while (true) {
            const quit = s.command(&p, default) catch |err| {
                try s.end();
                const msg: Str = switch (err) {
                    error.Command => "bad command",
                    error.Modifier => "bad modifier",
                    error.Dollar => "bad `$' command",
                    error.Expected => "address expected",
                    error.Close => "syntax error: `)' expected",
                    error.Paren => "unexpected `)'",
                    error.Eq => "unexpected `='",
                    error.BadNumber => "bad number",
                    error.Symbol => "symbol not found",
                    error.Wrap => "address wraparound",
                    error.ReadOnly => "read-only file",
                    error.Map => "Invalid map name",
                    error.MapBase => "Invalid base address",
                    error.MapEnd => "Invalid end address",
                    error.MapOffset => "Invalid file offset",
                    error.TooLong => "format too long",
                    error.TooDeep => "expression too deep",
                    error.Unmapped => {
                        try s.out.print("address 0x{x} not mapped\n", .{s.fault});
                        return false;
                    },
                    else => return err,
                };
                try s.out.print("{s}\n", .{msg});
                return false;
            };
            try s.end();
            if (quit) return true;
            p.space();
            if (p.accept(';')) continue;
            if (p.peek() != 0) try s.out.writeAll("newline expected\n");
            return false;
        }
    }
};

pub fn run(io: Io, a: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var quiet = false;
    var filename: ?Str = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-q")) quiet = true else if (filename != null or std.mem.startsWith(u8, arg, "-") or std.mem.findNone(u8, arg, "0123456789") == null) {
            std.debug.print("usage: db [-q] [file]\n", .{});
            return 1;
        } else filename = arg;
    }
    var s = Session{ .out = out, .lines = .{ .allocator = arena.allocator() } };
    const name = filename orelse "a.out";
    if (Io.Dir.cwd().readFileAlloc(io, name, arena.allocator(), .unlimited)) |data| {
        s.image = Image.init(arena.allocator(), name, data) catch |err| switch (err) {
            error.BadImage => {
                std.debug.print("db: {s}: invalid image\n", .{name});
                return 1;
            },
            else => return err,
        };
        s.data_map = try s.image.separateMap(arena.allocator());
        if (!quiet and s.image.elf) std.debug.print("{s}: linux {s} executable\n", .{ name, s.image.machine });
    } else |err| {
        const message = if (err == error.FileNotFound) "No such file or directory" else @errorName(err);
        std.debug.print("crackhdr {s}: {s}\n", .{ name, message });
    }
    var buf: [65536]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    while (try r.interface.takeDelimiter('\n')) |line| {
        if (try s.line(std.mem.trimEnd(u8, line, "\r"))) break;
        try out.flush();
    }
    return 0;
}

test "db left associative arithmetic and repeat formats" {
    var buf = Io.Writer.Allocating.init(std.testing.allocator);
    defer buf.deinit();
    var s = Session{ .out = &buf.writer };
    _ = try s.line("1+2*3=D; 1+(2*3)=D");
    _ = try s.line("10#8");
    _ = try s.line("0x44434241=S");
    _ = try s.line("#41=c");
    _ = try s.line("017+0t9=x");
    try std.testing.expectEqualStrings("\t\t9               \n\t\t7               \n\t\t16              \n\t\tABCD\n\t\tA\n\t\t0x18    \n", buf.written());
}
test "db rejects changes and recovers after malformed commands" {
    var buf = Io.Writer.Allocating.init(std.testing.allocator);
    defer buf.deinit();
    var s = Session{ .out = &buf.writer };
    _ = try s.line("1+");
    _ = try s.line("1?w 0");
    _ = try s.line("!echo");
    _ = try s.line("3=X");
    try std.testing.expectEqualStrings("address expected\nread-only file\nbad command\n\t\t0x3             \n", buf.written());
}
