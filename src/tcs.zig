const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const data = @import("tcsdata.zig");
const Charset = data.Charset;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const native = @import("builtin").cpu.arch.endian();

fn charset(name: Str) ?Charset {
    for (data.sets) |cs| if (std.ascii.eqlIgnoreCase(name, cs.name)) return cs;
    return null;
}

fn lookup(table: Str, index: usize) ?u21 {
    if (index >= table.len / 2) return null;
    const c = std.mem.readInt(u16, table[2 * index ..][0..2], .little);
    if (c == 65535 and table.ptr != data.tabnextstep.ptr) return null;
    return c;
}

pub fn htmlEntity(name: Str) ?u21 {
    if (name.len == 0) return null;
    if (name[0] == '#') {
        const hex = name.len >= 2 and std.ascii.toLower(name[1]) == 'x';
        return std.fmt.parseInt(u21, if (hex) name[2..] else name[1..], if (hex) 16 else 10) catch null;
    }
    for (data.entities) |entry| {
        const key = entry[0];
        if (std.mem.eql(u8, name, key[@intFromBool(key[0] == '_')..])) return entry[1];
    }
    return null;
}

fn tamil(table: []const u21, r: u21, reverse: bool) ?u21 {
    const i: usize = @intFromBool(reverse);
    for (0..table.len / 2) |j| if (table[2 * j + i] == r) return table[2 * j + 1 - i];
    return null;
}

const Converter = struct {
    out: *Io.Writer,
    from: Charset,
    to: Charset,
    reverse: std.AutoHashMapUnmanaged(u21, usize) = .empty,
    silent: bool = false,
    clean: bool = false,
    verbose: bool = false,
    bytes_in: usize = 0,
    bytes_out: usize = 0,
    runes: usize = 0,
    errors: usize = 0,
    shifted: bool = false,
    bom: bool = false,
    pending: ?u21 = null,

    fn prepare(c: *Converter, a: Allocator) !void {
        for (0..c.to.map.len / 2) |i| if (lookup(c.to.map, i)) |r| try c.reverse.put(a, r, i);
    }
    fn bytes(c: *Converter, s: Str) !void {
        try c.out.writeAll(s);
        c.bytes_out += s.len;
    }
    fn encoded(c: *Converter, r: u21) !void {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.wtf8Encode(if (r > 0x10ffff) 0xfffd else r, &buf);
        try c.bytes(buf[0..n]);
    }
    fn tuneOut(c: *Converter, r: u21) !void {
        if (c.pending) |last| {
            c.pending = null;
            if (std.mem.findScalar(u21, &data.t2, r)) |i| {
                try c.encoded(last - 1 + @as(u21, @intCast(i)));
                return;
            }
            try c.encoded(last);
        }
        if (tamil(&data.t3, r, false)) |t| c.pending = t else try c.encoded(tamil(&data.t1, r, false) orelse r);
    }
    fn tuneIn(c: *Converter, r: u21) !void {
        if (r >= 0xe210 and r <= 0xe38c and r % 16 < data.t2.len) {
            if (r >= 0xe380) {
                try c.emit(0x0b95);
                try c.emit(0x0bcd);
                try c.emit(0x0bb7);
            } else try c.emit(tamil(&data.t3, r - r % 16 + 1, true) orelse 0xfffd);
            if (r % 16 != 1) try c.emit(data.t2[r % 16]);
        } else if (r == 0xe38d) {
            for ([_]u21{ 0xbB6, 0xbcd, 0xbb0, 0xbc0 }) |v| try c.emit(v);
        } else if (r >= 0xe3d0 and r <= 0xe3d7 and r != 0xe3d3) {
            const alt = [_]u21{ 0xba3, 0xbb1, 0xba9, 0, 0xba3, 0xbb2, 0xbb3, 0xba9 };
            try c.emit(alt[r - 0xe3d0]);
            try c.emit(if (r < 0xe3d3) 0xbbe else 0xbc8);
        } else try c.emit(tamil(&data.t1, r, true) orelse r);
    }
    fn emit(c: *Converter, r: u21) !void {
        c.runes += 1;
        switch (c.to.kind) {
            .utf, .utf1 => return c.encoded(r),
            .tune => return c.tuneOut(r),
            .html => {
                if (r < 128) return c.encoded(r);
                var buf: [40]u8 = undefined;
                for (data.entities) |entry| {
                    if (r == entry[1] and entry[0][0] != '_') return c.bytes(try std.fmt.bufPrint(&buf, "&{s};", .{entry[0]}));
                }
                return c.bytes(try std.fmt.bufPrint(&buf, "&#{d};", .{r}));
            },
            .unicode, .be, .le => {
                var buf: [2]u8 = undefined;
                const order = if (c.to.kind == .unicode) native else if (c.to.kind == .be) std.builtin.Endian.big else .little;
                std.mem.writeInt(u16, &buf, @truncate(r), order);
                return c.bytes(&buf);
            },
            else => {},
        }
        if (c.to.kind != .table and r < 128) {
            if (c.shifted) {
                try c.bytes("\x1b(B");
                c.shifted = false;
            }
            return c.encoded(r);
        }
        const n = c.reverse.get(r) orelse {
            if (!c.silent) std.debug.print("tcs: rune 0x{x} not in output cs\n", .{r});
            c.errors += 1;
            if (!c.clean) try c.bytes(if (c.to.kind == .table) "\xfd" else "?");
            return;
        };
        const row = n / 100;
        const cell = n % 100;
        switch (c.to.kind) {
            .table => try c.bytes(&.{@intCast(n)}),
            .big5 => try c.bytes(&.{ @intCast(161 + n / 157), @intCast(if (n % 157 < 63) 64 + n % 157 else 98 + n % 157) }),
            .kr => try c.bytes(&.{ @intCast(161 + n / 94), @intCast(161 + n % 94) }),
            .gb, .ujis => try c.bytes(&.{ @intCast(160 + row), @intCast(160 + cell) }),
            .iso => {
                if (!c.shifted) try c.bytes("\x1b$B");
                c.shifted = true;
                try c.bytes(&.{ @intCast(32 + row), @intCast(32 + cell) });
            },
            .sjis => {
                const lead = (row - 1) / 2 + 129;
                const tail = if (row % 2 == 0) cell + 158 else if (cell >= 64) cell + 64 else cell + 63;
                try c.bytes(&.{ @intCast(if (lead >= 160) lead + 64 else lead), @intCast(tail) });
            },
            else => unreachable,
        }
    }

    fn convert(c: *Converter, bytes_in: Str, path: Str) !void {
        var s = bytes_in;
        var endian = if (c.from.kind == .unicode) native else if (c.from.kind == .be) std.builtin.Endian.big else .little;
        if (c.from.kind == .unicode and s.len >= 2) {
            if (std.mem.startsWith(u8, s, "\xfe\xff")) {
                endian = .big;
                s = s[2..];
            } else if (std.mem.startsWith(u8, s, "\xff\xfe")) {
                endian = .little;
                s = s[2..];
            }
        }
        if (c.to.kind == .unicode and !c.bom) {
            try c.bytes(if (native == .little) "\xff\xfe" else "\xfe\xff");
            c.bom = true;
        }
        var iso = false;
        while (s.len != 0) {
            const b = s[0];
            var n: usize = 1;
            const r: ?u21 = switch (c.from.kind) {
                .table => lookup(c.from.map, b),
                .unicode, .be, .le => blk: {
                    if (s.len < 2) break :blk null;
                    n = 2;
                    break :blk std.mem.readInt(u16, s[0..2], endian);
                },
                .utf, .utf1, .html, .tune => blk: {
                    if (c.from.kind == .html and b == '&') {
                        if (std.mem.findScalar(u8, s[1..@min(s.len, 40)], ';')) |end| {
                            if (htmlEntity(s[1 .. 1 + end])) |v| {
                                n = end + 2;
                                break :blk v;
                            }
                        }
                    }
                    if (c.from.kind == .html or c.from.kind == .utf1 or c.from.kind == .tune) {
                        const required: usize = switch (b) {
                            0...127 => 1,
                            128...223 => 2,
                            224...239 => 3,
                            else => 4,
                        };
                        if (s.len < required) break;
                    }
                    const v = utf.decode(s).?;
                    n = v.width;
                    if (v.width == 1 and b >= 128) break :blk null;
                    break :blk v.value;
                },
                else => blk: {
                    const kind = c.from.kind;
                    if ((kind == .jis or kind == .iso) and b == 27 and s.len >= 3) {
                        iso = s[1] == '$';
                        s = s[3..];
                        continue;
                    }
                    if ((b < 128 and (!iso or b < 33)) or (kind == .big5 and b < 161)) break :blk if (kind == .big5 and b == 26) 10 else b;
                    if (s.len == 1) break :blk null;
                    const low: usize = s[1];
                    const high: usize = b;
                    n = 2;
                    if (kind == .big5) {
                        const col = if (low >= 64 and low <= 126) low - 64 else if (low >= 161 and low <= 254) low - 98 else break :blk null;
                        break :blk lookup(c.from.map, (high - 161) * 157 + col);
                    }
                    if (kind == .sjis or (kind == .jis and b >= 129 and b <= 159)) {
                        if (b >= 161 and b <= 223) {
                            n = 1;
                            break :blk 0xff61 + @as(u21, b) - 161;
                        }
                        if (b < 129 or low < 64) break :blk null;
                        const row = (high - @as(usize, if (high >= 224) 193 else 129)) * 2 + 1 + @as(usize, @intFromBool(low >= 159));
                        const col = if (low >= 159) low - 158 else if (low >= 128) low - 64 else low - 63;
                        break :blk lookup(c.from.map, row * 100 + col);
                    }
                    if (kind == .ujis and high == 142 and low >= 161) break :blk 0xff61 + @as(u21, @intCast(low)) - 161;
                    if ((high & 127) < 33 or (low & 127) < 33) break :blk null;
                    const row = (high & 127) - 33;
                    const col = (low & 127) - 33;
                    break :blk lookup(c.from.map, if (kind == .kr) row * 94 + col else (row + 1) * 100 + col + 1);
                },
            };
            if (r) |v| {
                if (c.from.kind == .tune) try c.tuneIn(v) else try c.emit(v);
            } else {
                const offset = c.bytes_in + bytes_in.len - s.len;
                if (!c.silent) switch (c.from.kind) {
                    .utf, .utf1 => std.debug.print("tcs: bad UTF sequence near byte {d} in input\n", .{offset}),
                    .unicode, .be, .le => std.debug.print("tcs: odd byte count in {s}\n", .{path}),
                    else => std.debug.print("tcs: bad char 0x{x} near byte {d} in {s}\n", .{ b, offset, path }),
                };
                if (!c.clean or (c.from.kind != .utf and c.from.kind != .utf1)) c.errors += 1;
                if (!c.clean) try c.emit(0xfffd);
            }
            s = s[n..];
        }
        c.bytes_in += bytes_in.len;
        if (c.pending) |r| {
            try c.encoded(r);
            c.pending = null;
        }
    }
};

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var c = Converter{ .out = out, .from = charset("utf").?, .to = charset("utf").? };
    defer c.reverse.deinit(alloc);
    var args = argv;
    var list = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, i| switch (flag) {
            's' => c.silent = true,
            'c' => c.clean = true,
            'v' => c.verbose = true,
            'l' => list = true,
            'f', 't' => {
                const name = if (i < arg.len) arg[i..] else blk: {
                    if (args.len == 0) return error.Usage;
                    const n = args[0];
                    args = args[1..];
                    break :blk n;
                };
                const cs = charset(name) orelse {
                    std.debug.print("tcs: charset `{s}' unknown\n", .{name});
                    return 1;
                };
                if (flag == 'f') c.from = cs else if (cs.kind == .jis) return error.Usage else c.to = cs;
                break;
            },
            else => return error.Usage,
        };
    }
    if (list) {
        std.debug.print("{s}", .{if (c.verbose) "character sets:\n" else "cs:"});
        for (data.sets) |cs| {
            std.debug.print("{c}{s}{s}", .{ if (c.verbose) @as(u8, '\t') else @as(u8, ' '), cs.name, if (cs.kind == .jis) "(from)" else "" });
            if (c.verbose) std.debug.print("\t{s}\n", .{cs.description});
        }
        if (!c.verbose) std.debug.print("\n", .{});
        return 0;
    }
    if (c.verbose) c.silent = false;
    try c.prepare(alloc);
    var buf: [8192]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const file = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
        defer if (args.len != 0) file.close(io);
        var reader = file.readerStreaming(io, &buf);
        const bytes = try reader.interface.allocRemaining(alloc, .unlimited);
        defer alloc.free(bytes);
        try c.convert(bytes, if (args.len == 0) "stdin" else args[i]);
    }
    if (c.verbose) std.debug.print("tcs: {d} input bytes, {d} runes, {d} output bytes ({d} errors)\n", .{ c.bytes_in, c.runes, c.bytes_out, c.errors });
    return @intFromBool(c.errors != 0 and !c.silent);
}

test "tcs converts legacy code pages, Japanese and HTML entities" {
    const cases = [_]struct { Str, Str, Str, Str }{
        .{ "windows-1252", "utf", "\x80\xe9", "€é" },
        .{ "utf", "ms-kanji", "こんにちは", "\x82\xb1\x82\xf1\x82\xc9\x82\xbf\x82\xcd" },
        .{ "html", "utf", "&amp; &#x41; &eacute;", "& A é" },
        .{ "utf", "unicode-be", "日", "\x65\xe5" },
        .{ "utf", "big5", "中", "\xa4\xa4" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        var c = Converter{ .out = &w, .from = charset(case[0]).?, .to = charset(case[1]).? };
        defer c.reverse.deinit(std.testing.allocator);
        try c.prepare(std.testing.allocator);
        try c.convert(case[2], "stdin");
        try std.testing.expectEqualStrings(case[3], w.buffered());
    }
}

/// Decode a named charset from a MIME part inside the message arena.
pub fn toUtf(a: Allocator, name: Str, data_in: Str) !Str {
    const cs = charset(name) orelse return data_in;
    var out = Io.Writer.Allocating.init(a);
    var c = Converter{ .out = &out.writer, .from = cs, .to = charset("utf").?, .silent = true };
    defer c.reverse.deinit(a);
    try c.prepare(a);
    try c.convert(data_in, "");
    return out.written();
}
