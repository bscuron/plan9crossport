const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Set = struct {
    text: Str,
    last: ?u21 = null,
    end: u21 = 0,

    fn rune(s: *Set) !u21 {
        const r = utf.decode(s.text) orelse return error.InvalidRange;
        s.text = s.text[r.width..];
        if (r.value != '\\' or s.text.len == 0) return r.value;
        const hex = s.text[0] == 'x';
        if (hex) s.text = s.text[1..];
        const base: u21 = if (hex) 16 else 8;
        var n: u21 = 0;
        var count: usize = 0;
        while (count < s.text.len and count < @as(usize, if (hex) 4 else 3)) : (count += 1) {
            const digit = std.fmt.charToDigit(s.text[count], @intCast(base)) catch break;
            n = n * base + digit;
        }
        if (count == 0) {
            if (hex) return 'x';
            const escaped = utf.decode(s.text).?;
            s.text = s.text[escaped.width..];
            return escaped.value;
        }
        if (!hex and n > 255) return error.InvalidOctal;
        s.text = s.text[count..];
        return n;
    }

    fn next(s: *Set) !?u21 {
        if (s.last) |last| {
            if (last < s.end) {
                s.last = last + 1;
                return s.last;
            }
            s.end = 0;
            if (s.text.len > 1 and s.text[0] == '-') {
                s.text = s.text[1..];
                const limit = try s.rune();
                if (limit < last) return error.InvalidRange;
                // An empty span must not extend a smaller following rune.
                if (limit > last) {
                    s.end = limit;
                    s.last = last + 1;
                    return s.last;
                }
            }
        }
        if (s.text.len == 0) return null;
        s.last = try s.rune();
        return s.last;
    }
};

const Options = struct { delete: bool = false, complement: bool = false, squeeze: bool = false };

const byteio = @import("byteio.zig");
// Use pointer receivers so a membership test never copies a whole
// Unicode bitmap, even in a debug build.
const RuneSet = struct {
    bits: [(utf.max + 1) / 8]u8 = @splat(0),

    fn set(s: *RuneSet, index: usize) void {
        s.bits[index / 8] |= @as(u8, 1) << @as(u3, @truncate(index));
    }
    fn isSet(s: *const RuneSet, index: usize) bool {
        return s.bits[index / 8] & (@as(u8, 1) << @as(u3, @truncate(index))) != 0;
    }
};

// If the excluded runes fill the entire complement map, tr.c retains
// the value that ended its first destination scan (zero or EOF).
const exhausted = utf.max + 1;

const Translation = struct {
    options: Options,
    source: RuneSet = .{},
    squeezed: RuneSet = .{},
    map: []u21 = &.{},
    fallback: u21 = 0,
    last: ?u21 = null,

    fn prepare(tr: *Translation, a: std.mem.Allocator, src: Str, dst: Str) !void {
        var from = Set{ .text = src };
        var to = Set{ .text = dst };
        var high: u21 = 0;
        while (try from.next()) |r| {
            if (tr.options.delete or tr.options.complement) tr.source.set(r);
            high = @max(high, r);
        }
        if (tr.options.delete) {
            while (try to.next()) |r| tr.squeezed.set(r);
            return;
        }

        if (tr.options.complement) {
            tr.fallback = exhausted;
            while (try to.next()) |r| {
                if (r == 0) {
                    tr.fallback = 0;
                    break;
                }
                high = @max(high, r);
                tr.squeezed.set(r);
            }
            to = .{ .text = dst };
        }

        tr.map = try a.alloc(u21, @as(usize, high) + 1);
        var replacement: u21 = 0;
        for (tr.map, 0..) |*value, i| {
            if (tr.options.complement and !tr.source.isSet(i)) {
                replacement = try to.next() orelse replacement;
                value.* = replacement;
                tr.fallback = replacement;
            } else value.* = @intCast(i);
        }
        if (tr.options.complement) return;

        // Validate the entire source first, then consume the destination
        // in order so a conflicting duplicate precedes later escape errors.
        from = .{ .text = src };
        while (try from.next()) |r| {
            replacement = try to.next() orelse replacement;
            if (tr.source.isSet(r) and tr.map[r] != replacement) return error.Ambiguous;
            tr.source.set(r);
            tr.map[r] = replacement;
            tr.squeezed.set(replacement);
        }
        while (try to.next()) |r| tr.squeezed.set(r);
    }

    fn apply(tr: *Translation, input: u21) ?u21 {
        var r = input;
        if (tr.options.delete) {
            if (tr.source.isSet(r) != tr.options.complement) return null;
        } else if (r < tr.map.len) {
            r = tr.map[r];
        } else if (tr.options.complement) {
            r = tr.fallback;
        }
        // BITSET(t, -1) selects bit 7 of byte 0 in the reference.
        if (tr.options.squeeze and tr.last == r and tr.squeezed.isSet(if (r == exhausted) 7 else r)) return null;
        tr.last = r;
        return if (r == exhausted) utf.Runeerror else r;
    }

    fn stream(tr: *Translation, io: Io) !void {
        var input: [4096]u8 = undefined;
        var output: [4096]u8 = undefined;
        var held: usize = 0;
        while (true) {
            const n = byteio.read(io, .stdin(), input[held..]) catch |err| {
                if (err == error.EndOfStream) return;
                return error.ReadFailed;
            };
            var remaining = input[0 .. held + n];
            var used: usize = 0;
            while (remaining.len != 0) {
                // readrune consumes the nominal width even when chartorune
                // returns Runeerror after examining only one byte.
                const width = utf.required(remaining[0]);
                if (remaining.len < width) break;
                const r = utf.decode(remaining[0..width]).?.value;
                remaining = remaining[width..];
                const translated = tr.apply(r) orelse continue;
                var buf: [utf.UTFmax]u8 = undefined;
                const size = utf.runetochar(&buf, translated);
                if (used + size >= output.len) {
                    byteio.writeAll(io, .stdout(), output[0..used]) catch return error.WriteFailed;
                    used = 0;
                }
                @memcpy(output[used..][0..size], buf[0..size]);
                used += size;
            }
            // Flush before every refill, even when a producer has supplied
            // only the first bytes of the next rune.
            byteio.writeAll(io, .stdout(), output[0..used]) catch return error.WriteFailed;
            held = remaining.len;
            @memmove(input[0..held], remaining);
        }
    }
};

fn fail(name: Str, message: Str) u8 {
    std.debug.print("{f}: {s}\n", .{ utf.fmtString(name), message });
    return 1;
}

pub fn run(io: Io, a: std.mem.Allocator, name: Str, argv: Args) !u8 {
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    var args = argv;
    var opts = Options{};
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'c' => opts.complement = true,
            'd' => opts.delete = true,
            's' => opts.squeeze = true,
            else => return fail(name, "bad option"),
        };
    }
    const one = opts.delete and !opts.squeeze;
    if (args.len != @as(usize, if (one) 1 else 2)) return fail(name, "arg count");
    var tr = Translation{ .options = opts };
    defer a.free(tr.map);
    tr.prepare(a, args[0], if (one) "" else args[1]) catch |err| switch (err) {
        error.InvalidRange => return fail(name, "Invalid range specification"),
        error.InvalidOctal => return fail(name, "char>0377"),
        error.Ambiguous => return fail(name, "ambiguous translation"),
        error.OutOfMemory => return fail(name, "can't allocate memory"),
    };
    tr.stream(io) catch |err| switch (err) {
        error.ReadFailed => return fail(name, "read error"),
        error.WriteFailed => return fail(name, "write error"),
    };
    return 0;
}

test "tr ranges, escaped runes, squeeze and repeated final destination" {
    var tr = Translation{ .options = .{ .squeeze = true } };
    defer std.testing.allocator.free(tr.map);
    try tr.prepare(std.testing.allocator, "a-c\\x03bb", "XY");
    var input = Io.Reader.fixed("abbaλcc");
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    while (try utf.read(&input)) |r| {
        if (tr.apply(r.value)) |v| try utf.write(&out, v);
    }
    try std.testing.expectEqualStrings("XYXY", out.buffered());
}

test "tr reports map allocation failure" {
    var tr = Translation{ .options = .{} };
    try std.testing.expectError(error.OutOfMemory, tr.prepare(std.testing.failing_allocator, "x", "a"));
}

test "tr terminal empty span stops at the operand boundary" {
    var range = Set{ .text = "a-a" };
    try std.testing.expectEqual(@as(?u21, 'a'), try range.next());
    try std.testing.expectEqual(@as(?u21, null), try range.next());
}
