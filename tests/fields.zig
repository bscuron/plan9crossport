const std = @import("std");
const p9 = @import("plan9");
const t = std.testing;
const Cstr = [*:0]const u8;

extern fn getfields([*:0]u8, [*]Cstr, c_int, c_int, Cstr) c_int;
extern fn gettokens([*:0]u8, [*]Cstr, c_int, Cstr) c_int;
extern fn tokenize([*:0]u8, [*]Cstr, c_int) c_int;
extern fn quotestrdup(Cstr) [*:0]u8;
extern fn unquotestrdup(Cstr) [*:0]u8;
extern fn needsrcquote(c_int) c_int;

test "lib9 byte quoting and bounded splitting" {
    for (0..256) |c| try t.expectEqual(needsrcquote(@intCast(c)) != 0, p9.quote.needsrcquote(@intCast(c)));
    const subjects = [_][:0]const u8{
        "",                 " ",          "a",                      "ab''c", "don''t", "'don''t' 'next'", " 'xx", "a\t''\n", "a,b,,c,",
        "'x,y',abc",
        "α,β,γ",
        "λfooλλbar",
        "x'y z'foo\t\tbar", "one\r\ntwo", "#alice#bob##charles###",
    };
    for (subjects) |text| {
        const quoted = quotestrdup(text);
        defer std.c.free(quoted);
        const plain = unquotestrdup(text);
        defer std.c.free(plain);
        const q = try p9.quote.quotestrdup(t.allocator, text, null);
        defer t.allocator.free(q);
        const u = try p9.quote.unquotestrdup(t.allocator, text);
        defer t.allocator.free(u);
        try t.expectEqualStrings(std.mem.span(quoted), q);
        try t.expectEqualStrings(std.mem.span(plain), u);
        for ([_][:0]const u8{ " \t\r\n", ",", "#", "λ" }) |set| {
            var expected: [6]Cstr = undefined;
            var got: [6][]const u8 = undefined;
            for (0..7) |n| {
                for (0..4) |mode| {
                    const original = try t.allocator.dupeSentinel(u8, text, 0);
                    defer t.allocator.free(original);
                    const copy = try t.allocator.dupe(u8, text);
                    defer t.allocator.free(copy);
                    const len: usize = @intCast(switch (mode) {
                        0, 1 => getfields(original, &expected, @intCast(n), @intCast(mode), set),
                        2 => gettokens(original, &expected, @intCast(n), set),
                        else => tokenize(original, &expected, @intCast(n)),
                    });
                    const count = switch (mode) {
                        0, 1 => p9.fields.getfields(copy, got[0..n], mode == 1, set),
                        2 => p9.fields.gettokens(copy, got[0..n], set),
                        else => p9.fields.tokenize(copy, got[0..n]),
                    };
                    try t.expectEqual(len, count);
                    for (0..len) |i| try t.expectEqualStrings(std.mem.span(expected[i]), got[i]);
                    try t.expectEqualStrings(original, copy);
                }
            }
        }
    }
}

extern fn cistrcmp(Cstr, Cstr) c_int;
extern fn cistrncmp(Cstr, Cstr, c_int) c_int;
extern fn cistrstr(Cstr, Cstr) ?Cstr;
extern fn strecpy([*]u8, [*]u8, Cstr) [*]u8;

test "lib9 comparisons, substring positions and byte copies" {
    const cases = [_][:0]const u8{ "", "a", "A", "AB", "aB", "abC", "α", "aα", "Ä", "ä", "\xff", "a\x00b" };
    for (cases) |a| {
        for (cases) |b| {
            try t.expectEqual(cistrcmp(a, b), p9.utf.cistrcmp(a, b));
            for (0..6) |n| {
                try t.expectEqual(cistrncmp(a, b, @intCast(n)), p9.utf.cistrncmp(a, b, n));
            }
            const pos: ?usize = if (cistrstr(a, b)) |p| @intFromPtr(p) - @intFromPtr(a.ptr) else null;
            try t.expectEqual(pos, p9.utf.cistrstr(a, b));
        }
        for (0..6) |n| {
            var expected: [6]u8 = @splat(0xab);
            var got = expected;
            const end = strecpy(&expected, expected[n..].ptr, a);
            try t.expectEqual(@intFromPtr(end) - @intFromPtr(&expected), p9.utf.strecpy(got[0..n], a));
            try t.expectEqualStrings(&expected, &got);
        }
    }
}

extern fn enc16([*]u8, c_int, [*]const u8, c_int) c_int;
extern fn enc32([*]u8, c_int, [*]const u8, c_int) c_int;
extern fn enc64([*]u8, c_int, [*]const u8, c_int) c_int;
extern fn dec16([*]u8, c_int, [*]const u8, c_int) c_int;
extern fn dec32([*]u8, c_int, [*]const u8, c_int) c_int;
extern fn dec64([*]u8, c_int, [*]const u8, c_int) c_int;

test "lib9 binary conversions at every output boundary" {
    inline for (.{ enc16, enc32, enc64, dec16, dec32, dec64 }, .{ "enc16", "enc32", "enc64", "dec16", "dec32", "dec64" }) |reference, name| {
        for ([_][]const u8{ "\xff\xb3\x82\x7f\xce\xab\xc0\xde\xff\xff", "z2q34tvrbs78xp9j", &@as([8]u8, @splat(0)), "Ab+! /cd==ef0Zf7" }) |input| {
            for (0..input.len + 1) |n| {
                for (1..36) |limit| {
                    if (comptime reference == dec32) {
                        if (limit < n * 5 / 8) continue;
                    }
                    var expected: [36]u8 = @splat(0xab);
                    var got = expected;
                    const count = reference(&expected, @intCast(limit), input.ptr, @intCast(n));
                    const written: ?usize = @field(p9.encoding, name)(got[0..limit], input[0..n]);
                    try t.expectEqual(count, if (written) |w| @as(c_int, @intCast(w)) else -1);
                    try t.expectEqualSlices(u8, &expected, &got);
                }
            }
        }
    }
}

extern fn snprint([*]u8, c_int, Cstr, ...) c_int;
extern fn encodefmt(*anyopaque) c_int;
extern fn fmtinstall(c_int, *const fn (*anyopaque) callconv(.c) c_int) c_int;

// Run before tests that replace the global lib9 h flag.
test "lib9 count conversions store output units at each conversion" {
    const Counts = struct { b: i8, h: i16, i: c_int, l: c_long, ll: i64 };
    const pattern = "λ%130d%hhn-%hn %nα%ln🐈%lln";
    var want: Counts = undefined;
    var got: Counts = undefined;
    const args = [_]p9.format.Arg{
        .{ .int = 1 },                    .{ .count = .{ .byte = &got.b } }, .{ .count = .{ .short = &got.h } },
        .{ .count = .{ .int = &got.i } }, .{ .count = .{ .long = &got.l } }, .{ .count = .{ .vlong = &got.ll } },
    };
    var buf: [192]u8 = undefined;
    var runes: [192]u32 = undefined;
    const n = snprint(&buf, buf.len, pattern, @as(c_int, 1), &want.b, &want.h, &want.i, &want.l, &want.ll);
    try t.expectEqual(@as(usize, @intCast(n)), try p9.format.snprint(&buf, pattern, &args));
    try t.expectEqualDeep(want, got);
    const nr = runesnprint(&runes, runes.len, pattern, @as(c_int, 1), &want.b, &want.h, &want.i, &want.l, &want.ll);
    try t.expectEqual(@as(usize, @intCast(nr)), try p9.format.runesnprint(&runes, pattern, &args));
    try t.expectEqualDeep(want, got);
}

test "lib9 encodefmt byte precision, case and padding" {
    const input = "Hello\x00\xff world, hello again. The longer string exercises dynamic allocation.";
    inline for (.{ "H", "lH", "<", "[" }) |verb| {
        const v = verb[verb.len - 1];
        try t.expectEqual(0, fmtinstall(v, encodefmt));
        var reg: p9.format.Registry = .{};
        try reg.fmtinstall(v, p9.format.encodefmt);
        for (0..input.len + 1) |n| {
            var expected: [256]u8 = undefined;
            const count = snprint(&expected, expected.len, "%-20.*" ++ verb, @as(c_int, @intCast(n)), input.ptr);
            var buf: [256]u8 = undefined;
            var out = std.Io.Writer.fixed(&buf);
            try p9.encoding.encodefmt(t.allocator, &out, .{ .width = 20, .precision = n, .left = true }, v, verb.len == 2, input);
            try t.expectEqualStrings(expected[0..@intCast(count)], out.buffered());
            const len = try reg.printBounded(&buf, "%-20.*" ++ verb, &.{ .{ .int = @intCast(n) }, .{ .str = input } });
            try t.expectEqualStrings(expected[0..@intCast(count)], buf[0..len]);
        }
    }
}

extern fn cleanname([*:0]u8) Cstr;
extern fn unsharp(Cstr) Cstr;
extern fn get9root() Cstr;

test "lib9 paths, parent barriers and sharp prefixes" {
    const a = t.allocator;
    const parts = [_][]const u8{ "", ".", "..", "...", "a", "α", "a/..", "../b", "x//y", "/." };
    for (parts) |x| for (parts) |y| for (parts) |z| {
        var orig: [64]u8 = undefined;
        const input = try std.fmt.bufPrintSentinel(&orig, "{s}/{s}/{s}", .{ x, y, z }, 0);
        var copy = orig;
        try t.expectEqualStrings(std.mem.span(cleanname(input.ptr)), p9.cleanname(copy[0..input.len]));
    };
    for ([_][:0]const u8{ "#9", "#d", "#9/", "#9/font", "#d/3", "#9x", "#da", "#9//foo", "#9\\foo", "/x", "#" }) |s| {
        const expected = unsharp(s);
        defer if (expected != s.ptr) std.c.free(@ptrCast(@constCast(expected)));
        const actual = try p9.unsharp(a, std.mem.span(get9root()), s);
        defer a.free(actual);
        try t.expectEqualStrings(std.mem.span(expected), actual);
    }
}

extern fn dirmodefmt(*anyopaque) c_int;

test "lib9 directory mode precedence and permissions" {
    try t.expectEqual(0, fmtinstall('M', dirmodefmt));
    for ([_]u32{ 0, 0x80000000, 0x40000000, 0x08000000, 0x00800000, 0x00100000, 0x00200000, 0xfff00000 }) |kind| {
        for ([_]u32{ 0, 0x02000000, 0x20000000, 0x22000000 }) |flags| {
            for (0..512) |bits| {
                const mode = kind | flags | @as(u32, @intCast(bits));
                var buf: [16]u8 = undefined;
                const n = snprint(&buf, buf.len, "%M", @as(c_ulong, mode));
                try t.expectEqualStrings(buf[0..@intCast(n)], &p9.ninep.dirmodefmt(mode));
            }
        }
    }
}

const Dir = extern struct {
    kind: u16,
    dev: c_uint,
    qid: extern struct { path: u64, version: c_ulong, kind: u8 },
    mode: c_ulong,
    atime: c_ulong,
    mtime: c_ulong,
    length: i64,
    name: Cstr,
    uid: Cstr,
    gid: Cstr,
    muid: Cstr,
    uidnum: c_uint,
    gidnum: c_uint,
    muidnum: c_uint,
    ext: Cstr,
};
extern fn nulldir(*Dir) void;
extern fn sizeD2M(*Dir) c_uint;
extern fn convD2M(*Dir, [*]u8, c_uint) c_uint;
extern fn statcheck([*]const u8, c_uint) c_int;

test "lib9 null directory, stat sizing and short writes" {
    var d: Dir = undefined;
    nulldir(&d);
    var stat = p9.ninep.Stat.nulldir();
    for ([_][:0]const u8{ "", "α/file", "file\x00ignored" }) |name| {
        d.name = name;
        stat.name = name;
        try t.expectEqual(sizeD2M(&d), stat.sizeD2M());
        for (0..70) |size| {
            var expected: [70]u8 = @splat(0xab);
            var got = expected;
            const n = convD2M(&d, &expected, @intCast(size));
            try t.expectEqual(n, try stat.convD2M(got[0..size]));
            try t.expectEqualSlices(u8, &expected, &got);
            try t.expectEqual(statcheck(&expected, @intCast(size)) == 0, p9.ninep.Stat.statcheck(got[0..size]));
        }
        stat.mode = 0o755;
        d.mode = stat.mode;
        stat.uid = "user";
        d.uid = "user";
    }
}

extern fn convM2D([*]const u8, c_uint, *Dir, ?[*]u8) c_uint;
test "lib9 convM2D reads exactly one record with optional string storage" {
    const stat: p9.ninep.Stat = .{ .name = "abc", .uid = "α", .gid = "x", .length = 37 };
    var buf: [80]u8 = @splat(0xaa);
    const size = try stat.convD2M(&buf);
    buf[0] = 0;
    try t.expect(!p9.ninep.Stat.statcheck(buf[0..size]));
    for (0..buf.len + 1) |n| {
        var d: Dir = undefined;
        var expected: [32]u8 = @splat(0xcc);
        var got = expected;
        const count = convM2D(&buf, @intCast(n), &d, &expected);
        if (count == 0) {
            try t.expectError(error.ShortBuffer, p9.ninep.Stat.convM2D(buf[0..n], &got));
            continue;
        }
        const parsed = try p9.ninep.Stat.convM2D(buf[0..n], &got);
        try t.expectEqual(count, parsed.consumed);
        try t.expectEqualSlices(u8, &expected, &got);
        try t.expectEqualStrings(std.mem.span(d.uid), parsed.entry.uid);
        try t.expectEqualStrings(std.mem.span(d.name), parsed.entry.name);
    }
    const numeric = try p9.ninep.Stat.convM2D(&buf, null);
    try t.expectEqual(size, numeric.consumed);
    try t.expectEqual(37, numeric.entry.length);
    try t.expectEqualStrings("", numeric.entry.name);
    var short: [3]u8 = undefined;
    try t.expectError(error.ShortBuffer, p9.ninep.Stat.convM2D(&buf, &short));
}

extern fn read9pmsg(c_int, [*]u8, c_uint) c_int;
test "lib9 raw reader distinguishes invalid sizes from truncated input" {
    for (0..11) |size| {
        var src: [10]u8 = @splat('x');
        std.mem.writeInt(u32, src[0..4], @intCast(size), .little);
        for (0..11) |n| {
            var fds: [2]c_int = undefined;
            try t.expectEqual(0, std.c.pipe(&fds));
            defer _ = std.c.close(fds[0]);
            const sent = std.c.write(fds[1], &src, n);
            _ = std.c.close(fds[1]);
            try t.expectEqual(@as(isize, @intCast(n)), sent);
            var expected: [9]u8 = @splat(0xab);
            var got = expected;
            const count = read9pmsg(fds[0], &expected, expected.len);
            var reader = std.Io.Reader.fixed(src[0..n]);
            const result = p9.ninep.read9pmsg(&reader, &got);
            if (count < 0) try t.expectError(error.InvalidLength, result) else try t.expectEqual(@as(usize, @intCast(count)), try result);
            try t.expectEqualSlices(u8, &expected, &got);
        }
    }
}

// C owns the Fcall layout. Keep opaque storage with room for all 16
// path elements and Qids, and compare the public wire representation.
extern fn sizeS2M(*anyopaque) c_uint;
extern fn convS2M(*anyopaque, [*]u8, c_uint) c_uint;
extern fn convM2S([*]u8, c_uint, *anyopaque) c_uint;

test "lib9 Fcall sizing and in-place conversions" {
    const p = p9.ninep;
    for (std.enums.values(p.Kind)) |kind| {
        var msg = p.Message{ .kind = kind, .tag = 0x1234, .version = "9P2000", .fid = 134, .msize = 8192, .uname = "u", .aname = "", .name = "α", .ename = "error", .nwalk = 3, .offset = 0xabcdef12345, .data = "a\x00b", .stat = "x\x00y", .qid = .{ .kind = 1, .version = 2, .path = 12345 }, .count = 3, .unixfd = 47 };
        msg.names[0] = "α";
        msg.names[2] = "file";
        msg.qids[1].path = 0x123456789;
        var got: [512]u8 = @splat(0xab);
        const size = (try msg.encode(&got)).len;
        var orig = got;
        var fcall: [2048]u8 align(16) = @splat(0);
        try t.expectEqual(size, convM2S(&orig, orig.len, &fcall));
        const decoded = try p.Message.convM2S(&got);
        try t.expectEqual(size, decoded.consumed);
        try t.expectEqualSlices(u8, &orig, &got);
        try t.expectEqual(sizeS2M(&fcall), try decoded.message.sizeS2M());
        for ([_]usize{ 0, size - 1, size, size + 1 }) |limit| {
            var expected: [512]u8 = @splat(0xac);
            var actual = expected;
            const n = convS2M(&fcall, &expected, @intCast(limit));
            try t.expectEqual(n, try decoded.message.convS2M(actual[0..limit]));
            try t.expectEqualSlices(u8, &expected, &actual);
        }
    }
}

extern fn fcallfmt(*anyopaque) c_int;
extern fn dirfmt(*anyopaque) c_int;
fn compareFcall(msg: p9.ninep.Message) !void {
    var wire: [2048]u8 = undefined;
    const n = try msg.convS2M(&wire);
    var fcall: [2048]u8 align(16) = @splat(0);
    try t.expectEqual(n, convM2S(&wire, @intCast(n), &fcall));
    var expected: [1024]u8 = undefined;
    var got: [512]u8 = undefined;
    const printed = snprint(&expected, expected.len, "%F", &fcall);
    try t.expectEqualStrings(expected[0..@intCast(printed)], p9.ninep.fcallfmt(&got, &msg));
}

test "lib9 Fcall and directory diagnostic formats" {
    const p = p9.ninep;
    try t.expectEqual(0, fmtinstall('F', fcallfmt));
    try t.expectEqual(0, fmtinstall('M', dirmodefmt));
    try t.expectEqual(0, fmtinstall('D', dirfmt));
    var d: Dir = undefined;
    nulldir(&d);
    d.name = "α";
    d.mode = 0o755;
    d.qid.version = 0xffffffff;
    d.atime = 0xffffffff;
    d.mtime = 0xffffffff;
    var stat: [200]u8 = undefined;
    const record = stat[0..convD2M(&d, &stat, stat.len)];
    var expected: [256]u8 = undefined;
    var got: [160]u8 = undefined;
    const printed = snprint(&expected, expected.len, "%D", &d);
    try t.expectEqualStrings(expected[0..@intCast(printed)], p.dirfmt(&got, try p.Stat.decode(record)));
    for (std.enums.values(p.Kind)) |kind| {
        var msg = p.Message{ .kind = kind, .tag = 0x1234, .version = "9P2000", .fid = p.nofid, .msize = 8192, .uname = "u", .aname = "", .name = "α", .ename = "error", .nwalk = 3, .offset = 0xabcdef12345, .data = "a\x00b", .stat = record, .qid = .{ .kind = 0xff, .version = 2, .path = 12345 }, .count = 3, .unixfd = 47, .perm = 0o777 };
        msg.names[0] = "α";
        msg.names[2] = "file";
        msg.qids[1].path = 0x123456789;
        try compareFcall(msg);
    }
    try compareFcall(.{ .kind = .Rstat, .stat = "xxx" });
    try compareFcall(.{ .kind = .Twrite, .data = "hello\nworld" });
    try compareFcall(.{ .kind = .Rread, .data = &@as([90]u8, @splat(0xff)) });
    try compareFcall(.{ .kind = .Rerror, .ename = &@as([600]u8, @splat('a')) });
}

const CTm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    zone: [4]u8,
    tzoff: c_int,
};
extern fn p9gmtime(c_long) *CTm;
extern fn p9localtime(c_long) *CTm;
extern fn p9asctime(*CTm) Cstr;
extern fn p9ctime(c_long) Cstr;
extern fn p9tm2sec(*CTm) c_long;

test "lib9 GMT, local wall time, date strings and reverse conversions" {
    const cal = p9.calendar;
    const path = if (std.c.getenv("timezone")) |p| std.mem.span(p) else null;
    for ([_]c_long{ -2208988800, -86401, -1, 0, 1, 86400, 951782400, 978307199, 1234567890, 1583650799, 1583650800, 1583650801, 1604210399, 1604210400, 1604210401, 1700000000, 2000000000 }) |stamp| {
        for ([_]bool{ false, true }) |local| {
            var expected = if (local) p9localtime(stamp).* else p9gmtime(stamp).*;
            var actual = if (local) cal.localtime(t.io, path, stamp) else cal.gmtime(stamp);
            inline for (.{ "sec", "min", "hour", "mday", "mon", "year", "wday", "yday" }) |key| {
                try t.expectEqual(@field(expected, key), @field(actual, key));
            }
            try t.expectEqualSlices(u8, &expected.zone, &actual.zone);
            var buf: [30]u8 = undefined;
            try t.expectEqualStrings(std.mem.span(p9asctime(&expected)), cal.asctime(&buf, actual));
            try t.expectEqual(p9tm2sec(&expected), try cal.tm2sec(t.io, path, actual));
            expected.mday = 0;
            actual.mday = 0;
            try t.expectEqual(p9tm2sec(&expected), try cal.tm2sec(t.io, path, actual));
        }
        var buf: [30]u8 = undefined;
        try t.expectEqualStrings(std.mem.span(p9ctime(stamp)), cal.ctime(t.io, path, &buf, stamp));
    }
}

// Run before libip replaces the C formatter's E conversion.
test "lib9 extended floating precision, significant digit trimming and exponent suffixes" {
    var expected: [1600]u8 = undefined;
    var got: [1600]u8 = undefined;
    for ([_][:0]const u8{ "%.253f", "%.324f", "%+0400.325f", "%-500.400e", "%.1000E", "%.253g", "%.1000G", "%#.325g", "%#.900G" }) |pattern| {
        for ([_]f64{ 0.0, -0.0, 1.25, -0.0625, 1.23e-5, 1.0e-290, 1.23456789e+265, std.math.floatMax(f64), std.math.inf(f64) }) |value| {
            const args = [_]p9.format.Arg{.{ .float = value }};
            for ([_]usize{ 9, 360, 1600 }) |limit| {
                errdefer std.debug.print("pattern {s}, value {e}, limit {d}\n", .{ pattern, value, limit });
                const n: usize = @intCast(snprint(&expected, @intCast(limit), pattern, value));
                const m = try p9.format.snprint(got[0..limit], pattern, &args);
                try t.expectEqualStrings(expected[0..n], got[0..m]);
            }
        }
    }
}

test "lib9 decimal correction across a 17-digit carry or borrow" {
    var c: [640]u8 = undefined;
    var z: [640]u8 = undefined;
    for ([_]f64{ 1e-305, 1e-292, 1e-250, 1e-25, 1e-4, 1, 1e6, 1e15, 1e24, 1e43, 1e308 }) |power| {
        for (0..5) |i| {
            const v: f64 = @bitCast(@as(u64, @bitCast(power)) + i - 2);
            for ([_][:0]const u8{ "%g", "%.14e", "%.17g", "%.2f", "%#.16G" }) |spec| {
                errdefer std.debug.print("format {s} input {e}\n", .{ spec, v });
                const n: usize = @intCast(snprint(&c, c.len, spec, v));
                const m = try p9.format.snprint(&z, spec, &.{.{ .float = v }});
                try t.expectEqualStrings(c[0..n], z[0..m]);
            }
        }
    }
}

test "lib9 format flags, width and precision over typed arguments" {
    var want: [512]u8 = undefined;
    var got: [512]u8 = undefined;
    for ([_][:0]const u8{ "%d", "%ud", "%08ux", "%#08ux", "%#o", "%#X", "%+8.3d", "%-12d", "% b", "%,d", "%'ux", "%'016ub", "%.0d", "%#.0o", "%hhd", "%uhd", "%+ud", "%-+09hd", "%#'012uo", "%+ #012ux", "%'#.14o", "%,12.8d", "%08.0d", "%4+7d" }) |spec| {
        for ([_]i32{ 0, 1, -1, 12, 255, -12345, 123456789, 2147483647, -2147483648 }) |value| {
            const n = snprint(&want, want.len, spec, value);
            var w = std.Io.Writer.fixed(&got);
            try p9.format.fmtprint(&w, spec, &.{.{ .int = value }});
            errdefer std.debug.print("spec {s} value {d}\n", .{ spec, value });
            try t.expectEqualStrings(want[0..@intCast(n)], w.buffered());
        }
    }
    for ([_][:0]const u8{ "%.2f", "%+.3f", "%9.4g", "%#.6G", "%-12.5e", "%012.3E", "%+010.2f", "%-010.2f", "%#.0g", "%#.3g", "%#.0e", "%#015.8g", "%.17g" }) |spec| {
        for ([_]f64{ 0.0, -0.0, -3.125, 1.0, 123456.789, 0.0000125, 9.995, 999.5, 0.000099995, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |value| {
            const n = snprint(&want, want.len, spec, value);
            var w = std.Io.Writer.fixed(&got);
            try p9.format.fmtprint(&w, spec, &.{.{ .float = value }});
            errdefer std.debug.print("spec {s} value {d}\n", .{ spec, value });
            try t.expectEqualStrings(want[0..@intCast(n)], w.buffered());
        }
    }
    const mixed = "%*.*s %% %C %llud %#llux";
    const n = snprint(&want, want.len, mixed, @as(c_int, -8), @as(c_int, 2), "λab".ptr, @as(c_int, 'λ'), @as(u64, 0xffffffffffffffff), @as(u64, 0xabcd0000ef));
    var w = std.Io.Writer.fixed(&got);
    try p9.format.fmtprint(&w, mixed, &.{ .{ .int = -8 }, .{ .int = 2 }, .{ .str = "λab" }, .{ .int = 'λ' }, .{ .uint = 0xffffffffffffffff }, .{ .uint = 0xabcd0000ef } });
    try t.expectEqualStrings(want[0..@intCast(n)], w.buffered());
}

extern fn Binit(*anyopaque, c_int, c_int) c_int;
extern fn Bprint(*anyopaque, Cstr, ...) c_int;
extern fn Bbuffered(*anyopaque) c_int;
extern fn Bterm(*anyopaque) c_int;
test "libbio Bprint boundaries, including split runes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for (8186..8195) |width| {
        const original = try tmp.dir.createFile(t.io, "c", .{ .read = true });
        defer original.close(t.io);
        const port = try tmp.dir.createFile(t.io, "zig", .{ .read = true });
        defer port.close(t.io);
        var bio: [9216]u8 align(16) = undefined;
        var w = p9.bio.Writer{ .io = t.io, .file = port };
        {
            try t.expectEqual(0, Binit(&bio, original.handle, 1));
            defer _ = Bterm(&bio);
            const fmt = "%*s%s %C %02d";
            const n = Bprint(&bio, fmt, @as(c_int, @intCast(width)), "".ptr, "🐈".ptr, @as(c_int, 'λ'), @as(c_int, 3));
            const written = try w.print(fmt, &.{ .{ .uint = width }, .{ .str = "" }, .{ .str = "🐈" }, .{ .int = 'λ' }, .{ .int = 3 } });
            try t.expectEqual(@as(usize, @intCast(n)), written);
            try t.expectEqual(@as(usize, @intCast(Bbuffered(&bio))), w.buffered());
        }
        try w.flush();
        var a: [8300]u8 = undefined;
        var b: [8300]u8 = undefined;
        try t.expectEqualStrings(a[0..try original.readPositionalAll(t.io, &a, 0)], b[0..try port.readPositionalAll(t.io, &b, 0)]);
    }
}

test "lib9 bounded output retains whole runes and reports the stored length" {
    const fmt = "🐈%5.2s%04d %C%%";
    for (1..28) |limit| {
        var want: [30]u8 = @splat(0xcc);
        var got = want;
        const n = snprint(&want, @intCast(limit), fmt, "αλx".ptr, @as(c_int, 123), @as(c_int, 'λ'));
        const count = try p9.format.snprint(got[0..limit], fmt, &.{ .{ .str = "αλx" }, .{ .int = 123 }, .{ .int = 'λ' } });
        try t.expectEqual(@as(usize, @intCast(n)), count);
        try t.expectEqualSlices(u8, &want, &got);
    }
}

extern fn runesnprint([*]u32, c_int, Cstr, ...) c_int;
extern fn runesmprint(Cstr, ...) [*:0]u32;
extern fn quotefmtinstall() void;

test "lib9 quoted fields in bounded byte and rune destinations" {
    quotefmtinstall();
    for ([_][:0]const u8{ "", "a", "abc def", "α🐈x", "α 'b", "a'b'c", "'", "\tfoo" }) |value| {
        for ([_][:0]const u8{ "%q", "%#q", "%-9q", "%.2q", "%7.3q", "α%q:", "%8s" }) |fmt| {
            const args = [_]p9.format.Arg{.{ .str = value }};
            const expected = runesmprint(fmt, value.ptr);
            defer std.c.free(expected);
            const allocated = try p9.format.runesmprint(t.allocator, fmt, &args);
            defer t.allocator.free(allocated);
            try t.expectEqualSlices(u32, std.mem.span(expected), allocated);
            for (1..22) |size| {
                errdefer std.debug.print("fmt {s} input {s} limit {d}\n", .{ fmt, value, size });
                var a: [24]u8 = @splat(0xcc);
                var b = a;
                const bytes = snprint(&a, @intCast(size), fmt, value.ptr);
                try t.expectEqual(@as(usize, @intCast(bytes)), try p9.format.snprint(b[0..size], fmt, &args));
                try t.expectEqualSlices(u8, &a, &b);
                var c: [24]u32 = @splat(0xdead);
                var d = c;
                const count = runesnprint(&c, @intCast(size), fmt, value.ptr);
                try t.expectEqual(@as(usize, @intCast(count)), try p9.format.runesnprint(d[0..size], fmt, &args));
                try t.expectEqualSlices(u32, &c, &d);
            }
        }
    }
}

extern fn fmtstrcpy(*anyopaque, Cstr) c_int;
test "lib9 last-installed custom conversion and Unicode verb" {
    const Custom = struct {
        fn first(f: *anyopaque) callconv(.c) c_int {
            return fmtstrcpy(f, "first");
        }
        fn second(f: *anyopaque) callconv(.c) c_int {
            return fmtstrcpy(f, "λabel");
        }
        fn firstZig(w: *std.Io.Writer, s: p9.format.Spec, _: *[]const p9.format.Arg) !void {
            try s.field.fmtstrcpy(w, "first");
        }
        fn secondZig(w: *std.Io.Writer, s: p9.format.Spec, _: *[]const p9.format.Arg) !void {
            try s.field.fmtstrcpy(w, "λabel");
        }
    };
    var reg = p9.format.Registry{};
    try t.expectEqual(0, fmtinstall('λ', Custom.first));
    try reg.fmtinstall('λ', Custom.firstZig);
    for (0..2) |pass| {
        if (pass != 0) {
            try t.expectEqual(0, fmtinstall('λ', Custom.second));
            try reg.fmtinstall('λ', Custom.secondZig);
        }
        const fmt = "[%8.3λ|%-7λ]";
        var want: [64]u8 = undefined;
        var got: [64]u8 = undefined;
        var out = std.Io.Writer.fixed(&got);
        const n = snprint(&want, want.len, fmt);
        try reg.print(&out, fmt, &.{});
        try t.expectEqualStrings(want[0..@intCast(n)], out.buffered());
    }
}

extern fn fmtfdinit(*anyopaque, c_int, [*]u8, c_int) c_int;
extern fn fmtfdflush(*anyopaque) c_int;
extern fn fmtprint(*anyopaque, Cstr, ...) c_int;
extern fn fprint(c_int, Cstr, ...) c_int;

test "lib9 buffered file boundaries, cumulative counts and fprint" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for (4..19) |size| {
        const original = try tmp.dir.createFile(t.io, "c", .{ .read = true });
        defer original.close(t.io);
        const port = try tmp.dir.createFile(t.io, "zig", .{ .read = true });
        defer port.close(t.io);
        var cf: [512]u8 align(16) = undefined;
        var a: [600]u8 = undefined;
        var b: [600]u8 = undefined;
        try t.expectEqual(0, fmtfdinit(&cf, original.handle, &a, @intCast(size)));
        var f = p9.format.fmtfdinit(t.io, port, b[0..size]);
        for (0..5) |i| {
            const fmt = "%s %C %03d";
            try t.expectEqual(0, fmtprint(&cf, fmt, "a🐈".ptr, @as(c_int, 'λ'), @as(c_int, @intCast(i))));
            try p9.format.fmtprint(&f.out, fmt, &.{ .{ .str = "a🐈" }, .{ .int = 'λ' }, .{ .uint = i } });
            try t.expectEqual((try original.stat(t.io)).size, (try port.stat(t.io)).size);
            if (i % 2 == 0) try t.expectEqual(@as(usize, @intCast(fmtfdflush(&cf))), try p9.format.fmtfdflush(&f));
        }
        const n = fprint(original.handle, "%255s🐈", "".ptr);
        try t.expectEqual(@as(usize, @intCast(n)), try p9.format.vfprint(t.io, port, "%255s🐈", &.{.{ .str = "" }}));
        try t.expectEqualStrings(a[0..try original.readPositionalAll(t.io, &a, 0)], b[0..try port.readPositionalAll(t.io, &b, 0)]);
    }
}

extern fn fmtstrinit(*anyopaque) c_int;
extern fn fmtstrflush(*anyopaque) [*:0]u8;
extern fn runefmtstrinit(*anyopaque) c_int;
extern fn runefmtstrflush(*anyopaque) [*:0]u32;
extern fn fmtrune(*anyopaque, c_int) c_int;

test "lib9 reusable byte and rune strings grow and rewind after each flush" {
    const fmt = p9.format;
    var cf: [512]u8 align(16) = undefined;
    var cr: [512]u8 align(16) = undefined;
    try t.expectEqual(0, fmtstrinit(&cf));
    defer std.c.free(fmtstrflush(&cf));
    try t.expectEqual(0, runefmtstrinit(&cr));
    defer std.c.free(runefmtstrflush(&cr));
    var f = try fmt.fmtstrinit(t.allocator);
    defer f.deinit();
    var r = try fmt.runefmtstrinit(t.allocator);
    defer r.deinit();
    quotefmtinstall();
    for ([_]usize{ 0, 1, 3, 8, 12, 100, 1, 0 }) |n| {
        for (0..n) |_| {
            const pattern = "%8q";
            for ([_]*[512]u8{ &cf, &cr }) |c| {
                try t.expectEqual(0, fmtprint(c, pattern, "a λ".ptr));
                try t.expectEqual(0, fmtrune(c, '🐈'));
            }
            for ([_]*std.Io.Writer{ &f.writer, &r.out }) |w| {
                try fmt.fmtvprint(w, pattern, &.{.{ .str = "a λ" }});
                try fmt.fmtrune(w, '🐈');
            }
        }
        try t.expectEqualStrings(std.mem.span(fmtstrflush(&cf)), try fmt.fmtstrflush(&f));
        try t.expectEqualSlices(u32, std.mem.span(runefmtstrflush(&cr)), try fmt.runefmtstrflush(&r));
    }
}

test "lib9 rune destinations preserve numeric rune values directly" {
    for ([_]c_int{ 0, 0xd800, 0x110000, -1 }) |r| {
        var a: [4]u32 = @splat(0xcc);
        var b = a;
        const n = runesnprint(&a, a.len, "%C!", r);
        try t.expectEqual(@as(usize, @intCast(n)), try p9.format.runesnprint(&b, "%C!", &.{.{ .int = r }}));
        try t.expectEqualSlices(u32, &a, &b);
    }
}

extern fn fmtlocaleinit(*anyopaque, ?Cstr, ?Cstr, ?Cstr) void;

test "lib9 locale grouping, numeric padding and decimal widths" {
    const Case = struct { dot: ?[:0]const u8, sep: ?[:0]const u8, groups: ?[:0]const u8 };
    var cf: [512]u8 align(16) = undefined;
    try t.expectEqual(0, fmtstrinit(&cf));
    defer std.c.free(fmtstrflush(&cf));
    var reg = p9.format.Registry{};
    for ([_]Case{
        .{ .dot = null, .sep = null, .groups = null },
        .{ .dot = "", .sep = "", .groups = "" },
        .{ .dot = ",", .sep = ".", .groups = "\x03\x02" },
        .{ .dot = "·", .sep = " ", .groups = "\x03\x7f" },
        .{ .dot = "::", .sep = "λ:", .groups = "\x02\x03\xff" },
    }) |c| {
        fmtlocaleinit(&cf, if (c.dot) |d| d.ptr else null, if (c.sep) |d| d.ptr else null, if (c.groups) |d| d.ptr else null);
        reg.fmtlocaleinit(c.dot, c.sep, c.groups);
        for ([_]c_int{ 0, 12, -1234, 123456789 }) |i| {
            for ([_][:0]const u8{ "%'d", "%'015d", "%'15.10d", "%'-15d", "%'o", "%'x", "%'b", "%,d" }) |pattern| {
                var buf: [256]u8 = undefined;
                var w = std.Io.Writer.fixed(&buf);
                try t.expectEqual(0, fmtprint(&cf, pattern.ptr, i));
                try reg.print(&w, pattern, &.{.{ .int = i }});
                try t.expectEqualStrings(std.mem.span(fmtstrflush(&cf)), w.buffered());
            }
        }
        for ([_][:0]const u8{ "%012.2f", "%-14.3e", "%12g", "%#.0f" }) |pattern| {
            var buf: [256]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try t.expectEqual(0, fmtprint(&cf, pattern.ptr, @as(f64, -12.5)));
            try reg.print(&w, pattern, &.{.{ .float = -12.5 }});
            try t.expectEqualStrings(std.mem.span(fmtstrflush(&cf)), w.buffered());
        }
    }
}

extern fn werrstr(Cstr, ...) void;
extern fn rerrstr([*]u8, c_uint) void;
extern fn errstr([*]u8, c_uint) c_int;

test "lib9 error context, swap and read truncation" {
    var reg = p9.format.Registry{};
    var a: [160]u8 = undefined;
    var b: [160]u8 = undefined;
    for ([_]c_int{ 0, 1, 119, 120, 124, 130 }) |width| {
        werrstr("λ");
        werrstr("%*s%r🐈", width, "".ptr);
        rerrstr(&a, a.len);
        try reg.werrstr("λ", &.{});
        try reg.werrstr("%*s%r🐈", &.{ .{ .int = width }, .{ .str = "" } });
        try t.expectEqualStrings(std.mem.sliceTo(&a, 0), b[0..reg.rerrstr(&b)]);
    }
    for (1..10) |size| {
        @memset(&a, 0xcc);
        _ = p9.utf.strecpy(&a, "replacement");
        b = a;
        werrstr("λ🐈abc");
        const status = errstr(&a, @intCast(size));
        var swapped: [128]u8 = undefined;
        rerrstr(&swapped, swapped.len);
        try t.expectEqual(0, status);
        try reg.werrstr("λ🐈abc", &.{});
        _ = reg.errstr(&b, size);
        try t.expectEqualSlices(u8, a[0..size], b[0..size]);
        try t.expectEqualStrings(std.mem.sliceTo(&swapped, 0), b[0..reg.rerrstr(&b)]);
    }
}

extern fn eipfmt(*anyopaque) c_int;
test "libip eipfmt addresses, masks, words, ethernet and field padding" {
    var registry = p9.format.Registry{};
    for ("EIiVMJ") |verb| {
        try t.expectEqual(0, fmtinstall(verb, eipfmt));
        try registry.fmtinstall(verb, p9.ip.eipfmt);
    }
    const compare = struct {
        fn run(reg: *const p9.format.Registry, format: Cstr, bytes: []const u8) !void {
            var a: [128]u8 = undefined;
            var b: [128]u8 = undefined;
            var w = std.Io.Writer.fixed(&b);
            const n = snprint(&a, a.len, format, bytes.ptr);
            try reg.print(&w, std.mem.span(format), &.{.{ .str = bytes }});
            try t.expectEqualStrings(a[0..@intCast(n)], w.buffered());
        }
    }.run;
    try compare(&registry, "%12.5J %V", &.{ 192, 0, 2, 1 });
    for (0..129) |bits| try compare(&registry, "%8M", &p9.ip.mask(@intCast(bits)));
    const words = [_]c_ulong{ 0x20010db8, 0, 0, 1 };
    try compare(&registry, "%i", std.mem.asBytes(&words));
    for ([_]Cstr{ "%E", "%#E", "%V", "%M", "%I", "%19.8I", "%-25I" }) |pattern| {
        for ([_][]const u8{ "::", "::1", "1::2:0:3:4:5:6", "2001:db8::", "192.0.2.1", "::ffff:192.0.2.1", "aaaa:bbbb:cccc:dddd:eeee:ffff:1234:5678" }) |value| {
            try compare(&registry, pattern, &try p9.ip.parseip(value));
        }
    }
}

extern fn v4parseip([*]u8, Cstr) Cstr;
extern fn v4parsecidr([*]u8, [*]u8, Cstr) Cstr;

test "libip classful IPv4 shorthand, masks and unconsumed suffixes" {
    for ([_]Cstr{ "", "10", "10.2", "10.2.3", "128.5.7", "192.0.2", "192.0.2.7/24", "10.5/0x10tail", "1.2.3.4/0", "172.16.4/33", "0xC0.00.02.010/020", "10.1.2.256/23suffix", "10.0.0.1/32", "10.0.0.1/-1", "1..2.3", "1.2.3.4.5", "abc" }) |s| {
        for ([_]u8{ 0, 0x77 }) |fill| {
            var original: [16]u8 = @splat(fill);
            var got: [4]u8 = @splat(fill);
            const rest = v4parseip(&original, s);
            try t.expectEqualStrings(std.mem.span(rest), p9.ip.v4parseip(&got, std.mem.span(s)));
            try t.expectEqualSlices(u8, original[0..4], &got);
            @memset(&original, fill);
            @memset(&got, fill);
            var expected_mask: [4]u8 = undefined;
            var actual_mask: [4]u8 = undefined;
            const suffix = v4parsecidr(&original, &expected_mask, s);
            try t.expectEqualStrings(std.mem.span(suffix), p9.ip.v4parsecidr(&got, &actual_mask, std.mem.span(s)));
            try t.expectEqualSlices(u8, original[0..4], &got);
            try t.expectEqualSlices(u8, &expected_mask, &actual_mask);
        }
    }
}

test "lib9 repeated widths and precision flags with negative stars" {
    var want: [256]u8 = undefined;
    var got: [256]u8 = undefined;
    const f = "[%6*d][%6.*d][%6*.*d][%.3.d][%.3.s][%**d]";
    const neg: c_int = -3;
    const arg: c_int = 12;
    const n = snprint(&want, want.len, f, neg, arg, neg, arg, neg, @as(c_int, 5), arg, arg, "abcdef".ptr, @as(c_int, 8), neg, arg);
    const args = [_]p9.format.Arg{
        .{ .int = neg },      .{ .int = arg }, .{ .int = neg }, .{ .int = arg },
        .{ .int = neg },      .{ .int = 5 },   .{ .int = arg }, .{ .int = arg },
        .{ .str = "abcdef" }, .{ .int = 8 },   .{ .int = neg }, .{ .int = arg },
    };
    const count = try p9.format.snprint(&got, f, &args);
    try t.expectEqualStrings(want[0..@intCast(n)], got[0..count]);
}

test "lib9 percent, byte, rune and unknown verb widths" {
    const spec = "[%5.0%][%-5.0%][%8.1Z][%-6Z][%9.0Z][%5.0c][%5.0C]";
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    var c: [128]u32 = undefined;
    var d: [128]u32 = undefined;
    const args = [_]p9.format.Arg{ .{ .int = 'x' }, .{ .int = 'λ' } };
    const n = snprint(&a, a.len, spec, @as(c_int, 'x'), @as(c_int, 'λ'));
    try t.expectEqualStrings(a[0..@intCast(n)], b[0..try p9.format.snprint(&b, spec, &args)]);
    const m = runesnprint(&c, c.len, spec, @as(c_int, 'x'), @as(c_int, 'λ'));
    try t.expectEqualSlices(u32, c[0..@intCast(m)], d[0..try p9.format.runesnprint(&d, spec, &args)]);
}

extern fn p9netmkaddr(Cstr, ?Cstr, ?Cstr) Cstr;
extern fn searchpath(Cstr) ?[*:0]u8;

test "lib9 network defaults, service splitting and bounded address construction" {
    var buf: [256]u8 = undefined;
    const long_host = &@as([249]u8, @splat('x')) ++ "界界界";
    const complete = "tcp!host!" ++ &@as([300]u8, @splat('x')) ++ "";
    for ([_][:0]const u8{
        "",            "host",
        "λ:service",
        "tcp!host",    "tcp!host!service",
        "unix!socket", "!",
        "!!",          "host:",
        "::1",         "src/path.zig",
        long_host,     complete,
    }) |addr| {
        for ([_]?[:0]const u8{ null, "", "udp" }) |net| {
            for ([_]?[:0]const u8{ null, "", "domain" }) |srv| {
                const want = p9netmkaddr(addr, if (net) |n| n.ptr else null, if (srv) |s| s.ptr else null);
                const got = try p9.netmkaddr(t.io, .cwd(), &buf, addr, net, srv);
                errdefer std.debug.print("address {s}\n", .{addr});
                try t.expectEqualStrings(std.mem.span(want), got);
            }
        }
    }
}

test "lib9 searchpath direct names, PATH and mid-name slashes" {
    const path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else null;
    for ([_][:0]const u8{ "/bin/sh", "sh", "./src", "./src/path.zig", "../not-present", "prefix/not-present", "../bin/sh", "sh/../sh" }) |name| {
        const want = searchpath(name);
        defer if (want) |s| std.c.free(s);
        const got = try p9.searchpath(t.io, t.allocator, .cwd(), path, name);
        defer if (got) |s| t.allocator.free(s);
        try t.expectEqual(want == null, got == null);
        if (want) |s| try t.expectEqualStrings(std.mem.span(s), got.?);
    }
}

extern fn opentemp([*:0]u8, c_int) c_int;

test "lib9 opentemp access modes, private permissions and ORCLOSE" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = std.Io.Dir.cwd();
    for ([_]std.Io.Dir.OpenFileOptions.Mode{ .read_only, .write_only, .read_write }, 0..) |mode, index| {
        for ([_]bool{ false, true }) |remove| {
            const name = try std.fs.path.joinZ(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "ref.XXXXXXXX" });
            defer t.allocator.free(name);
            const fd = opentemp(name, @as(c_int, @intCast(index)) | (if (remove) @as(c_int, 64) else 0));
            try t.expect(fd >= 0);
            const original = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
            defer original.close(t.io);
            var template = "zig.XXXXXXXX".*;
            const file = try p9.opentemp(t.io, tmp.dir, &template, .{ .mode = mode, .remove_on_close = remove });
            defer file.close(t.io);
            try t.expectEqual(std.c.fcntl(fd, std.posix.F.GETFL) & 3, std.c.fcntl(file.handle, std.posix.F.GETFL) & 3);
            try t.expectEqual((try original.stat(t.io)).permissions, (try file.stat(t.io)).permissions);
            if (remove) {
                try t.expectError(error.FileNotFound, cwd.access(t.io, name, .{}));
                try t.expectError(error.FileNotFound, tmp.dir.access(t.io, &template, .{}));
            } else {
                try cwd.access(t.io, name, .{});
                try tmp.dir.access(t.io, &template, .{});
            }
            if (mode != .read_only) {
                try file.writeStreamingAll(t.io, "temp");
                try t.expectEqual(4, (try file.stat(t.io)).size);
            }
        }
    }
}

extern fn readn(c_int, [*]u8, c_long) c_long;
extern fn p9write(c_int, [*]const u8, c_long) c_long;

test "lib9 readn and write counts include binary data and stop at EOF" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const original = try tmp.dir.createFile(t.io, "original", .{ .read = true });
    defer original.close(t.io);
    const port = try tmp.dir.createFile(t.io, "port", .{ .read = true });
    defer port.close(t.io);
    const data = "a\x00bxyz";
    for ([_][]const u8{ "", data[0..2], data[2..] }) |part| {
        const n = p9write(original.handle, part.ptr, @intCast(part.len));
        try t.expectEqual(@as(usize, @intCast(n)), try p9.write(t.io, port, part));
    }
    for ([_]std.Io.File{ original, port }) |f| try t.io.vtable.fileSeekTo(t.io.userdata, f, 0);
    for ([_]usize{ 0, 2, 7, 1 }) |size| {
        var a: [7]u8 = @splat(0xcc);
        var b = a;
        const n = readn(original.handle, &a, @intCast(size));
        try t.expectEqual(@as(usize, @intCast(n)), try p9.readn(t.io, port, b[0..size]));
        try t.expectEqualSlices(u8, &a, &b);
    }
}

// Install last since lib9's global table has no uninstall operation.
test "lib9 fmtinstall can replace a length flag with a conversion" {
    const Custom = struct {
        fn original(f: *anyopaque) callconv(.c) c_int {
            return fmtstrcpy(f, "custom");
        }
        fn zig(w: *std.Io.Writer, s: p9.format.Spec, _: *[]const p9.format.Arg) !void {
            try s.field.fmtstrcpy(w, "custom");
        }
    };
    var reg = p9.format.Registry{};
    try t.expectEqual(0, fmtinstall('h', Custom.original));
    try reg.fmtinstall('h', Custom.zig);
    const spec = "[%9.2h][%9h][%hlx]";
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    var out = std.Io.Writer.fixed(&b);
    const n = snprint(&a, a.len, spec);
    try reg.print(&out, spec, &.{});
    try t.expectEqualStrings(a[0..@intCast(n)], out.buffered());
}

extern fn parseip([*]u8, Cstr) c_ulong;
extern fn parseipmask([*]u8, Cstr) c_ulong;
extern fn parseether([*]u8, Cstr) c_int;

test "libip legacy words, omitted prefixes, embedded IPv4 and masks" {
    for ([_]Cstr{
        "",                      "10",           "10.1",        "10.2.3",         "172.16.42",              "192.0.2.3",        "1..2.3",
        "0xC0.00.02.010",        "10.1.2.256",   "10.1.2.3/24", "0x1234",         "bad",                    "1:2:3",            "1:2:",
        "::",                    "::1",          "1::2::3",     "2001:db8::abcd", "ffff:0:12345:1:2:3:4:5", "::ffff:192.0.2.7", "2001:db8::10.2",
        "1:2:3:4:5:6:127.0.0.1", "::0xc0.0.2.1", "  +a:0X1:-2", "face:7tail",     "/0",                     "/-7",              "/010",
        "/0x40",                 "/ 32suffix",   "/129",        "/999",           "/bad",                   "255.255.255.0",    "::ffff:255.255.255.0",
    }) |s| {
        var expected: [16]u8 = undefined;
        var got: [16]u8 = undefined;
        try t.expectEqual(parseip(&expected, s), try p9.ip.parseipInto(&got, std.mem.span(s)));
        try t.expectEqual(expected, got);
        try t.expectEqual(expected, try p9.ip.parseip(std.mem.span(s)));
        try t.expectEqual(parseipmask(&expected, s), try p9.ip.parseipmaskInto(&got, std.mem.span(s)));
        try t.expectEqual(expected, got);
        try t.expectEqual(expected, try p9.ip.parseipmask(std.mem.span(s)));
    }
}

extern fn defmask([*]const u8) *const [16]u8;
extern const v4prefix: [16]u8;

test "libip mapped prefix and class mask table" {
    const ip = p9.ip;
    try t.expectEqual(v4prefix, ip.v4prefix);
    var prev = ip.IPnoaddr;
    for ([_]u8{ 0, 63, 64, 127, 128, 191, 192, 255 }) |first| {
        const addr = ip.v4tov6(.{ first, 2, 3, 4 });
        const expected = defmask(&addr).*;
        try t.expectEqual(expected, ip.classmask[ip.CLASS(addr[ip.IPv4off..])]);
        try t.expectEqual(expected, ip.mask(ip.defmask(addr)));
        try t.expect(ip.ipcmp(prev, addr) < 0);
        try t.expect(ip.ipcmp(addr, prev) > 0);
        try t.expect(ip.ipmove(&prev, addr) == &prev);
        try t.expectEqual(0, ip.ipcmp(prev, addr));
    }
}

test "libip Ethernet pairs consume hexadecimal prefixes" {
    for ([_]Cstr{ "00:AA:bb:12:23:34", "abcdef123456", "aa:bbcc:ddeeffextra", "xy:f?:-1: 5:0x:5z", "", "a", "aa:bb:", "aa:bb:cc:dd:ee:f" }) |s| {
        var expected: [6]u8 = @splat(0x55);
        var got = expected;
        const text = std.mem.span(s);
        if (parseether(&expected, s) < 0) {
            try t.expectError(error.InvalidAddress, p9.ip.parseetherInto(&got, text));
            try t.expectError(error.InvalidAddress, p9.ip.parseether(text));
        } else {
            try p9.ip.parseetherInto(&got, text);
            try t.expectEqual(expected, try p9.ip.parseether(text));
        }
        try t.expectEqual(expected, got);
    }
}

extern fn v4tov6([*]u8, [*]const u8) void;
extern fn v6tov4([*]u8, [*]const u8) c_int;

test "libip mapped addresses and unspecified address conversions" {
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 127, 0, 0, 1 }, .{ 192, 0, 2, 42 }, .{ 255, 255, 255, 255 } }) |v4| {
        var v6: [16]u8 = undefined;
        v4tov6(&v6, &v4);
        try t.expectEqual(v6, p9.ip.v4tov6(v4));
        try t.expectEqual(v4, try p9.ip.v6tov4(v6));
    }
    for ([_]Cstr{ "::", "::1", "::ffff:0.0.0.0", "::ffff:192.0.2.42", "2001:db8::1" }) |s| {
        var v6: [16]u8 = undefined;
        _ = parseip(&v6, s);
        var v4: [4]u8 = @splat(0x55);
        var got = v4;
        if (v6tov4(&v4, &v6) < 0) {
            try t.expectError(error.NotIPv4, p9.ip.v6tov4Into(&got, v6));
            try t.expectError(error.NotIPv4, p9.ip.v6tov4(v6));
        } else {
            try p9.ip.v6tov4Into(&got, v6);
            try t.expectEqual(v4, try p9.ip.v6tov4(v6));
        }
        try t.expectEqual(v4, got);
    }
}

extern fn hnputs([*]u8, u16) void;
extern fn hnputl([*]u8, u32) void;
extern fn hnputv([*]u8, u64) void;
extern fn nhgets([*]const u8) u16;
extern fn nhgetl([*]const u8) u32;
extern fn nhgetv([*]const u8) u64;
extern fn ptclbsum([*]const u8, c_int) u16;

test "libip unaligned network byte order and protocol sums" {
    const ip = p9.ip;
    var expected: [80]u8 align(8) = @splat(0x55);
    var actual = expected;
    for ([_]u64{ 0, 1, 0x8090a0b0c0d0e0f0, 0xffffffffffffffff }) |number| {
        for (0..8) |i| {
            hnputs(expected[i..].ptr, @truncate(number));
            ip.hnputs(actual[i..][0..2], @truncate(number));
            try t.expectEqual(expected, actual);
            try t.expectEqual(nhgets(expected[i..].ptr), ip.nhgets(actual[i..][0..2]));
            hnputl(expected[i..].ptr, @truncate(number));
            ip.hnputl(actual[i..][0..4], @truncate(number));
            try t.expectEqual(expected, actual);
            try t.expectEqual(nhgetl(expected[i..].ptr), ip.nhgetl(actual[i..][0..4]));
            hnputv(expected[i..].ptr, number);
            ip.hnputv(actual[i..][0..8], number);
            try t.expectEqual(expected, actual);
            try t.expectEqual(nhgetv(expected[i..].ptr), ip.nhgetv(actual[i..][0..8]));
            for (0..65) |n| try t.expectEqual(ptclbsum(expected[i..].ptr, @intCast(n)), ip.ptclbsum(actual[i..][0..n]));
        }
    }
}

extern fn fmtstrtod(Cstr, *Cstr) f64;

fn compareDecimal(text: [:0]const u8) !void {
    var end: Cstr = undefined;
    const expected = fmtstrtod(text.ptr, &end);
    const result = p9.format.fmtstrtod(text);
    errdefer std.debug.print("fmtstrtod input: {s}\n", .{text});
    try t.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(result.value)));
    try t.expectEqualStrings(std.mem.span(end), result.rest);
}

test "lib9 fmtstrtod value bits and end pointers" {
    for ([_][:0]const u8{ "", " NaN", "+nan", "-Inf", "Infinity!", ".0e+9", "-0", "0x1a", "1.2.3", "1e2-3", "9007199254740993", "1e-312", "1.7976931348623157e308" }) |text|
        try compareDecimal(text);

    var rng = p9.lrand.init(123);
    for (0..5000) |i| {
        var buf: [96]u8 = undefined;
        const alphabet = "e...+-01234561237899009";
        const n = rng.next() % 46 + 1;
        for (buf[0..n]) |*c| c.* = alphabet[rng.next() % alphabet.len];
        const text = if (i < 2500) buf[0..n] else try std.fmt.bufPrint(&buf, "{d}.{d}e{d}", .{ rng.next(), rng.next(), @as(i32, @intCast(rng.next() % 680)) - 340 });
        buf[text.len] = 0;
        try compareDecimal(buf[0..text.len :0]);
    }
}

extern var _p9usepwlibrary: c_int;
extern fn dirfstat(c_int) ?*Dir;

test "lib9 numeric file owners when libthread disables account lookup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "entry", .{ .read = true });
    defer file.close(t.io);
    const saved = _p9usepwlibrary;
    defer _p9usepwlibrary = saved;
    _p9usepwlibrary = 0;
    const expected = dirfstat(file.handle) orelse return error.StatFailed;
    defer std.c.free(expected);
    var actual = try p9.fileio.dirfstatWithOptions(t.io, t.allocator, file, .{ .numeric_ids = true });
    defer actual.deinit();
    try t.expectEqualStrings(std.mem.span(expected.uid), actual.entry.uid);
    try t.expectEqualStrings(std.mem.span(expected.gid), actual.entry.gid);
    try t.expectEqualStrings(std.mem.span(expected.name), actual.entry.name);
    try t.expectEqual(expected.qid.path, actual.entry.qid.path);
}

extern fn dofmt(*anyopaque, Cstr) c_int;
extern fn fmtnullinit(*anyopaque) c_int;
extern fn runesprint([*]u32, Cstr, ...) c_int;

test "lib9 dofmt null sink counts runes and stops after its scratch buffer fills" {
    var cf: [512]u8 align(16) = undefined;
    try t.expectEqual(0, fmtnullinit(&cf));
    var scratch: [32]u32 = undefined;
    var zf = p9.format.fmtnullinit(&scratch);
    for ([_][:0]const u8{ "猫%%", "12345678901234567890123456789λ", "x", "later" }) |text| {
        const n = dofmt(&cf, text);
        if (n < 0) {
            try t.expectError(error.WriteFailed, p9.format.dofmt(&zf.out, text, &.{}));
        } else {
            try t.expectEqual(@as(usize, @intCast(n)), try p9.format.dofmt(&zf.out, text, &.{}));
        }
    }
}

test "lib9 runesprint caps the destination at 256 even on larger buffers" {
    var expected: [320]u32 = undefined;
    var got: [320]u32 = undefined;
    const text: [300:0]u8 = @splat('x');
    const n: usize = @intCast(runesprint(&expected, "%s", &text));
    try t.expectEqual(n, try p9.format.runesprint(&got, "%s", &.{.{ .str = &text }}));
    try t.expectEqualSlices(u32, expected[0 .. n + 1], got[0 .. n + 1]);
}

test "lib9 host errors, interrupted reads and explicit per-formatter overrides" {
    const saved = std.c._errno().*;
    defer std.c._errno().* = saved;
    var reg = p9.format.Registry{};
    var c: [256]u8 = undefined;
    var z: [256]u8 = undefined;
    const pattern = "error <%r> [%12.8r]";
    for ([_]std.c.E{ .SUCCESS, .INTR, .NOENT, .PERM, .INVAL, .RANGE }) |code| {
        std.c._errno().* = @backingInt(code);
        const n: usize = @intCast(snprint(&c, c.len, pattern));
        std.c._errno().* = @backingInt(code);
        const m = try p9.format.snprint(&z, pattern, &.{});
        try t.expectEqualStrings(c[0..n], z[0..m]);
        std.c._errno().* = @backingInt(code);
        rerrstr(&c, c.len);
        std.c._errno().* = @backingInt(code);
        try t.expectEqualStrings(std.mem.sliceTo(&c, 0), z[0..reg.rerrstr(&z)]);
    }
    try reg.werrstr("saved", &.{});
    std.c._errno().* = @backingInt(std.c.E.NOENT);
    try t.expectEqualStrings("saved", z[0..try reg.printBounded(&z, "%r", &.{})]);
    reg.systemError(null);
    std.c._errno().* = 0;
    try t.expectEqualStrings(p9.format.zeroError(), z[0..try reg.printBounded(&z, "%r", &.{})]);
}

test "lib9 bounded printers retain the prefix of incomplete formats" {
    for ([_][:0]const u8{ "λ%", "%", "abc%l", "123%04.", "🐈%%xyz%+" }) |pattern| {
        var c: [64]u8 = undefined;
        var z: [64]u8 = undefined;
        const n: usize = @intCast(snprint(&c, c.len, pattern));
        try t.expectEqual(n, try p9.format.snprint(&z, pattern, &.{}));
        try t.expectEqualSlices(u8, c[0 .. n + 1], z[0 .. n + 1]);
        var cr: [64]u32 = undefined;
        var zr: [64]u32 = undefined;
        const nr: usize = @intCast(runesnprint(&cr, cr.len, pattern));
        try t.expectEqual(nr, try p9.format.runesnprint(&zr, pattern, &.{}));
        try t.expectEqualSlices(u32, cr[0 .. nr + 1], zr[0 .. nr + 1]);
        try t.expectError(error.InvalidFormat, p9.format.smprint(t.allocator, pattern, &.{}));
    }
}

test "lib9 S and Q preserve raw values in rune destinations and encode byte destinations" {
    quotefmtinstall();
    const values = [_][:0]const u32{
        &.{ 'a', 0xd800, 0x110000, 0xffffffff, 'b' },
        &.{ 'λ', ' ', 0x1234, 0x110000 },
        &.{ '猫', 0x127, 0x1f408 },
        &.{ '\'', 'b', 0x124 },
    };
    for (values) |value| {
        for ([_][:0]const u8{ "%S", "%Q", "%#Q", "%-8.4Q!", "%8.3S", "%8.3Q", "λ%.0Q" }) |pattern| {
            const args = [_]p9.format.Arg{.{ .runes = value }};
            for (1..32) |limit| {
                errdefer std.debug.print("pattern {s} input {any} limit {d}\n", .{ pattern, value, limit });
                var bytes: [32]u8 = @splat(0xcc);
                var zbytes = bytes;
                const n: usize = @intCast(snprint(&bytes, @intCast(limit), pattern, value.ptr));
                try t.expectEqual(n, try p9.format.snprint(zbytes[0..limit], pattern, &args));
                try t.expectEqualSlices(u8, &bytes, &zbytes);
                var runes: [32]u32 = @splat(0xcc);
                var zrunes = runes;
                const nr: usize = @intCast(runesnprint(&runes, @intCast(limit), pattern, value.ptr));
                try t.expectEqual(nr, try p9.format.runesnprint(zrunes[0..limit], pattern, &args));
                try t.expectEqualSlices(u32, &runes, &zrunes);
            }
        }
    }
}

extern fn quotestrfmt(*anyopaque) c_int;
extern fn quoterunestrfmt(*anyopaque) c_int;

test "lib9 quote converters installed under alternate rune verbs" {
    var reg = p9.format.Registry{};
    try t.expectEqual(0, fmtinstall('Ω', quotestrfmt));
    try t.expectEqual(0, fmtinstall('Σ', quoterunestrfmt));
    try reg.fmtinstall('Ω', p9.format.quotestrfmt);
    try reg.fmtinstall('Σ', p9.format.quoterunestrfmt);
    const text = "α'b";
    const values: [:0]const u32 = &.{ 'λ', ' ', '界' };
    const pattern = "%8Ω:%-7.3Σ";
    const args = [_]p9.format.Arg{ .{ .str = text }, .{ .runes = values } };
    for (1..24) |limit| {
        var a: [24]u8 = @splat(0xcc);
        var b = a;
        const n: usize = @intCast(snprint(&a, @intCast(limit), pattern, text.ptr, values.ptr));
        try t.expectEqual(n, try reg.printBounded(b[0..limit], pattern, &args));
        try t.expectEqualSlices(u8, &a, &b);
        var c: [24]u32 = @splat(0xcc);
        var d = c;
        const nr: usize = @intCast(runesnprint(&c, @intCast(limit), pattern, text.ptr, values.ptr));
        try t.expectEqual(nr, try reg.printRunes(d[0..limit], pattern, &args));
        try t.expectEqualSlices(u32, &c, &d);
    }
}

test "lib9 positive custom handlers continue the field and nested fmtprint resets flags" {
    const Custom = struct {
        fn markC(f: *anyopaque) callconv(.c) c_int {
            if (fmtrune(f, 'λ') < 0) return -1;
            return 1;
        }
        fn mark(f: *p9.format.Fmt) !c_int {
            try f.fmtrune('λ');
            return 1;
        }
        fn nestedC(f: *anyopaque) callconv(.c) c_int {
            if (fmtprint(f, "[%ξd]", @as(c_int, 12)) < 0) return -1;
            return 1;
        }
        fn nested(f: *p9.format.Fmt) !c_int {
            try f.fmtprint("[%ξd]", &.{.{ .int = 12 }});
            return 1;
        }
        fn failC(_: *anyopaque) callconv(.c) c_int {
            return -1;
        }
        fn fail(_: *p9.format.Fmt) !c_int {
            return -1;
        }
    };
    var reg = p9.format.Registry{};
    try t.expectEqual(0, fmtinstall('ξ', Custom.markC));
    try t.expectEqual(0, fmtinstall('β', Custom.nestedC));
    try t.expectEqual(0, fmtinstall('ψ', Custom.failC));
    try p9.format.fmtinstall(&reg, 'ξ', Custom.mark);
    try p9.format.fmtinstall(&reg, 'β', Custom.nested);
    try p9.format.fmtinstall(&reg, 'ψ', Custom.fail);
    for ([_][:0]const u8{ "%6ξd", "π%ξ03d", "%ξξ+5d", "%8.3βd", "%βξ5d", "prefix%ψd" }) |pattern| {
        const args = [_]p9.format.Arg{.{ .int = 7 }};
        var a: [48]u8 = undefined;
        var b: [48]u8 = undefined;
        const n: usize = @intCast(snprint(&a, a.len, pattern, @as(c_int, 7)));
        try t.expectEqualStrings(a[0..n], b[0..try reg.printBounded(&b, pattern, &args)]);
        var c: [48]u32 = undefined;
        var d: [48]u32 = undefined;
        const m: usize = @intCast(runesnprint(&c, c.len, pattern, @as(c_int, 7)));
        try t.expectEqualSlices(u32, c[0..m], d[0..try reg.printRunes(&d, pattern, &args)]);
    }
}
