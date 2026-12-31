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
                s.end = try s.rune();
                if (s.end < last) return error.InvalidRange;
                if (s.end > last) {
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

// tr accumulates fullrune's nominal input width before chartorune,
// including when chartorune replaces a malformed sequence with Runeerror.
fn readRune(in: *Io.Reader, out: *Io.Writer) !?u21 {
    // A producer can wait for translated output before sending more input.
    // Flush before both an empty read and a partial multibyte refill.
    if (in.bufferedLen() == 0) try out.flush();
    const lead = in.peekByte() catch |err| if (err == error.EndOfStream) return null else return err;
    const width = utf.required(lead);
    if (in.bufferedLen() < width) try out.flush();
    const bytes = in.peek(width) catch |err| if (err == error.EndOfStream) return null else return err;
    const result = utf.decode(bytes).?.value;
    in.toss(bytes.len);
    return result;
}

fn translate(a: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, opts: Options, src: Str, dst: Str) !void {
    var from = Set{ .text = src };
    var to = Set{ .text = dst };
    var high: u21 = 0;
    while (try from.next()) |c| high = @max(high, c);
    // The complement pass ends its squeeze set on a zero destination,
    // then rewinds and includes that rune when building the replacement map.
    const complement = opts.complement and !opts.delete;
    while (try to.next()) |c| {
        if (complement and c == 0) break;
        high = @max(high, c);
    }
    to = .{ .text = dst };
    const map = try a.alloc(?u21, @as(usize, high) + 1);
    defer a.free(map);
    @memset(map, null);
    const squeezed = try a.alloc(bool, map.len);
    defer a.free(squeezed);
    @memset(squeezed, false);
    var replacement: u21 = 0;
    from = .{ .text = src };
    while (try from.next()) |c| {
        if (!opts.delete and !opts.complement) {
            replacement = try to.next() orelse replacement;
            if (map[c] != null and map[c].? != replacement) return error.Ambiguous;
            squeezed[replacement] = true;
        }
        map[c] = replacement;
    }
    while (try to.next()) |c| {
        if (complement and c == 0) break;
        squeezed[c] = true;
    }
    // Complement ranks count only code points outside the source set.
    if (complement) {
        to = .{ .text = dst };
        for (map, 0..) |*value, c| {
            if (value.* != null) {
                value.* = @intCast(c);
            } else {
                replacement = try to.next() orelse replacement;
                value.* = replacement;
            }
        }
    }
    var last: ?u21 = null;
    while (try readRune(in, out)) |r| {
        var c = r;
        const mapped = if (c <= high) map[c] else null;
        if (opts.delete) {
            if ((mapped != null) != opts.complement) continue;
        } else if (mapped) |v| {
            c = v;
        } else if (opts.complement) {
            c = replacement;
        }
        if (opts.squeeze and last == c and c <= high and squeezed[c]) continue;
        try utf.write(out, c);
        last = c;
    }
}

fn fail(message: Str) u8 {
    std.debug.print("tr: {s}\n", .{message});
    return 1;
}

pub fn run(io: Io, a: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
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
            else => return fail("bad option"),
        };
    }
    const one = opts.delete and !opts.squeeze;
    if (args.len != @as(usize, if (one) 1 else 2)) return fail("arg count");
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    translate(a, &input.interface, out, opts, args[0], if (one) "" else args[1]) catch |err| switch (err) {
        error.ReadFailed => return fail("read error"),
        error.WriteFailed => {
            // The launcher flushes on return. Do not retry a failed write
            // or replace tr's diagnostic with a second failure.
            out.end = 0;
            return fail("write error");
        },
        error.InvalidRange => return fail("Invalid range specification"),
        error.InvalidOctal => return fail("char>0377"),
        error.Ambiguous => return fail("ambiguous translation"),
        else => return err,
    };
    return 0;
}

test "tr ranges, escaped runes, squeeze and repeated final destination" {
    var in = Io.Reader.fixed("abbaλcc");
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try translate(std.testing.allocator, &in, &out, .{ .squeeze = true }, "a-c\\x03bb", "XY");
    try std.testing.expectEqualStrings("XYXY", out.buffered());
}
