const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const types = @import("filetypes.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const plain = "text/plain";
const octet = "application/octet-stream";
const sample_size = 6000;
const Result = struct { Str, Str };

fn starts(data: Str, prefix: Str) bool {
    return std.mem.startsWith(u8, data, prefix);
}
fn runes(data: Str) usize {
    var rest = data;
    var n: usize = 0;
    while (utf.decode(rest)) |r| {
        n += 1;
        rest = rest[r.width..];
    }
    return n;
}

const Stats = struct {
    ascii: [128]usize = @splat(0),
    lang: [types.languages.len]bool = @splat(false),
    guess: enum(u8) { ascii, extended, latin, unicode, binary } = .ascii,
    nulls: usize = 0,
    total: usize = 0,

    fn init(data: Str) Stats {
        var s: Stats = .{};
        var r = Io.Reader.fixed(data);
        while (utf.read(&r) catch unreachable) |rune| {
            s.total += 1;
            const c = rune.value;
            if (c == 0) {
                s.nulls += 1;
                continue;
            }
            const guess: @TypeOf(s.guess) = switch (c) {
                1...127 => if (std.ascii.isPrint(@intCast(c)) or std.ascii.isWhitespace(@intCast(c))) blk: {
                    s.ascii[c] += 1;
                    break :blk .ascii;
                } else .extended,
                0x81...0x9f => .binary,
                0xa0...0xff => .latin,
                else => blk: {
                    for (types.languages, 0..) |lang, i| if (c >= lang[0] and c <= lang[1]) {
                        s.lang[i] = true;
                        break;
                    };
                    break :blk .unicode;
                },
            };
            if (@backingInt(guess) > @backingInt(s.guess)) s.guess = guess;
        }
        return s;
    }

    fn languageCount(s: *const Stats) usize {
        var n: usize = 0;
        for (s.lang[0 .. s.lang.len - 2]) |seen| n += @intFromBool(seen);
        return n;
    }

    fn languages(s: *const Stats, out: *Io.Writer) !void {
        var printed = false;
        for ('a'..'z') |c| if (s.ascii[c] + s.ascii[c - 32] != 0) {
            try out.writeAll("Ascii");
            printed = true;
            break;
        };
        for (s.lang, types.languages, 0..) |seen, lang, i| {
            if (!seen or lang[0] == 0x4e00 or (lang[0] == 0x3400 and s.lang[i - 1])) continue;
            if (printed) try out.writeAll(" & ");
            try out.writeAll(lang[2]);
            printed = true;
        }
        if (!printed) try out.writeAll("UTF");
        try out.writeAll(" text");
    }

    fn count(s: *const Stats, chars: Str) usize {
        var n: usize = 0;
        for (chars) |c| n += s.ascii[c] + s.ascii[std.ascii.toLower(c)];
        return n;
    }

    fn english(s: *const Stats, data: Str) bool {
        if (s.guess != .ascii and s.guess != .extended) return false;
        var punct: usize = 0;
        var bad: usize = 0;
        for (data[0 .. data.len - 1], 1..) |c, i| if (std.mem.findScalar(u8, ".,)%;:?", c) != null) {
            punct += 1;
            if (data[i] != ' ' and data[i] != '\n') bad += 1;
        };
        const f = &s.ascii;
        return bad * 5 <= punct and f['>'] + f['<'] + f['/'] <= f['e'] and 2 * f[';'] <= f['e'] and s.count("AEIOU") * 5 >= data.len - f[' '] and s.count("ETAION") >= 10 * s.count("VJKQXZ");
    }

    fn source(s: *const Stats, data: Str) ?Str {
        if (s.guess == .binary or s.guess == .extended) return null;
        var words: [8]usize = @splat(0);
        var i: usize = 0;
        while (i < data.len) {
            if (!std.ascii.isAlphabetic(data[i])) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < data.len and std.ascii.isAlphabetic(data[i])) i += 1;
            // Use the reference dictionary order and its binary search.
            var low: usize = 0;
            var high: usize = types.words.len;
            while (low < high) {
                const mid = (low + high) / 2;
                const w = types.words[mid];
                switch (std.mem.order(u8, w[0], data[start..i])) {
                    .eq => {
                        words[w[1]] += 1;
                        break;
                    },
                    .lt => low = mid + 1,
                    .gt => high = mid,
                }
            }
        }
        if (words[4] >= 4) return "limbo program";
        const n = words[5];
        if ((((n >= 2 and words[6] >= n) or (n >= 1 and words[3] >= n)) and words[7] >= n and s.ascii['.'] >= n) or (words[0] >= 5 and s.ascii[';'] >= 5) or (s.ascii[';'] >= 10 and s.ascii['='] >= 10 and words[0] >= 1)) return if (words[3] > 0) "alef program" else "c program";
        return if (words[2] >= 2) "as program" else null;
    }
};

fn mail(text: Str) ?Result {
    var rest = text;
    var n: usize = 0;
    var mbox = false;
    while (std.mem.cutScalar(u8, rest, '\n')) |line| {
        if (rest.len == text.len and starts(line[0], "From ")) {
            if (std.mem.find(u8, line[0], " remote from ") != null) {
                n += 1;
                rest = line[1];
                continue;
            }
            mbox = true;
        }
        rest = line[1];
        if (line[0].len == 0) break;
        if (line[0][0] == ' ' or line[0][0] == '\t') continue;
        const field = std.mem.cutScalar(u8, line[0], ':') orelse break;
        for ([_]Str{ "from", "date", "to", "subject", "received", "reply to", "sender" }) |key| if (std.ascii.eqlIgnoreCase(key, field[0])) {
            n += 1;
            break;
        };
    }
    if (n >= 3) return .{ "email file", "message/rfc822" };
    return if (mbox) .{ "mail box", plain } else null;
}

fn html(data: Str) bool {
    var rest = data;
    var n: usize = 0;
    while (std.mem.cutScalar(u8, rest, '<')) |start| {
        const tag = std.mem.cutScalar(u8, start[1], '>') orelse break;
        rest = tag[1];
        const name = if (starts(tag[0], "/")) tag[0][1..] else tag[0];
        for ([_]Str{ "title", "body", "head", "strong", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "li", "dl", "br", "em" }) |key| if (name.len <= key.len and std.ascii.eqlIgnoreCase(name, key[0..name.len])) {
            n += 1;
            if (n >= 6) return true;
            break;
        };
    }
    return false;
}

fn tar(data: Str) ?Result {
    if (data.len < 512 or data[0] == 0) return null;
    const expected = std.fmt.parseInt(u32, std.mem.trim(u8, data[148..156], " \x00"), 8) catch return null;
    var sum: u32 = 0;
    for (data[0..512], 0..) |c, i| sum += if (148 <= i and i < 156) ' ' else c;
    if (sum != expected) return null;
    if (starts(data[257..], "ustar\x00")) return .{ "posix tar archive", "application/x-ustar" };
    return .{ "tar archive", "application/x-tar" };
}

fn entropy(data: Str) bool {
    if (data.len < 64) return false;
    var buckets: [8]i32 = @splat(-8);
    for (data[0..64]) |b| buckets[b >> 5] += 1;
    var sum: i32 = 0;
    for (buckets) |n| sum += n * n;
    return sum <= 194;
}

fn font(io: Io, path: Str, data: Str) bool {
    var tokens = std.mem.tokenizeAny(u8, data, " \t\n");
    var n: usize = 0;
    while (tokens.next()) |word| {
        _ = std.fmt.parseInt(u32, word, 0) catch break;
        _ = std.fmt.parseInt(u32, tokens.next() orelse return false, 0) catch return false;
        if (n != 0) {
            const name = tokens.next() orelse return false;
            var buf: [1024]u8 = undefined;
            const prefix = if (std.mem.findScalarLast(u8, path, '/')) |idx| path[0 .. idx + 1] else "";
            const file = if (starts(name, "/")) name else std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, name }) catch return false;
            if (std.mem.findScalar(u8, file, 0) != null) return false;
            Io.Dir.cwd().access(io, file, .{}) catch return false;
        }
        n += 1;
    }
    return n > 1;
}

fn imageNumber(field: Str) ?u32 {
    if (field[11] != ' ') return null;
    return std.fmt.parseInt(u32, std.mem.trimStart(u8, field[0..11], " "), 10) catch null;
}

fn picture(data: Str, length: u64) ?Str {
    if (data.len < 60) return null;
    var chan = std.mem.trim(u8, data[0..12], " ");
    if (chan.len == 0) return null;
    const old = std.ascii.isDigit(chan[0]);
    var depth: u64 = 0;
    if (old) {
        depth = @as(u64, 1) << (std.fmt.parseInt(u4, chan, 10) catch return null);
    } else {
        while (chan.len > 0) {
            chan = chan[1..];
            const end = std.mem.findNone(u8, chan, "0123456789") orelse chan.len;
            depth += std.fmt.parseInt(u8, chan[0..end], 10) catch return null;
            chan = chan[end..];
        }
        if (depth != 8 and depth != 16 and depth != 24 and depth != 32) return null;
    }
    var xy: [4]u64 = undefined;
    for (&xy, 1..) |*v, i| v.* = imageNumber(data[12 * i ..]) orelse return null;
    if (xy[2] < xy[0] or xy[3] < xy[1]) return null;
    const row = (xy[2] * depth + 7) / 8 - xy[0] * depth / 8;
    const len = 60 +| row *| (xy[3] - xy[1]);
    if (length < len +| 12) return if (old) "old plan 9 image" else "plan 9 image";
    // The reference assumes a subfont if the pixels extend beyond its
    // sample buffer. Within that buffer all three fields must be present.
    if (len +| 36 <= sample_size + 1) {
        if (len + 36 > data.len) return null;
        for (0..3) |i| {
            _ = imageNumber(data[@as(usize, @intCast(len)) + i * 12 ..]) orelse return null;
        }
    }
    return if (old) "old subfont file" else "subfont file";
}

fn identify(io: Io, path: Str, length: u64, data: Str, s: *const Stats, buf: []u8) !Result {
    if (data.len == 0) return .{ "empty file", plain };
    if (s.nulls == s.total) return .{ "first block all null bytes", octet };
    var header: [20]u8 = @splat(0);
    const size = @min(data.len, header.len);
    @memcpy(header[0..size], data[0..size]);
    const word = std.mem.readInt(u32, header[0..4], .little);
    for (types.magic) |m| if (word & m[1] == m[0]) return .{ m[2], m[3] };
    for (types.prefixes) |p| if (starts(data, p[0])) return .{ p[1], p[2] };
    const text = std.mem.sliceTo(data, 0);
    if (starts(text, "TYPE=")) return .{ try std.fmt.bufPrint(buf, "{s} picture", .{std.mem.sliceTo(text[5..], '\n')}), octet };
    if (starts(text, "#!")) {
        const cmd = text[2..][0 .. std.mem.findAny(u8, text[2..], " \n\r") orelse text.len - 2];
        const name = if (std.mem.cutScalarLast(u8, cmd, '/')) |parts| parts[1] else cmd;
        return .{ try std.fmt.bufPrint(buf, "{s} executable file script", .{name}), plain };
    }
    if (starts(data, "FORM") and starts(header[8..], "AIFF")) return .{ "aiff audio", "audio/x-aiff" };
    if (mail(text)) |result| return result;
    if (tar(data)) |result| return result;
    if (html(data)) return .{ "HTML file", "text/html" };
    if (s.source(data)) |name| return .{ name, plain };
    if (entropy(data)) return .{ if (starts(data, "\x1f\x8b") or starts(data, "\x1f\x9d")) "compressed" else "encrypted", octet };
    if (font(io, path, text)) return .{ "font file", plain };
    if (picture(data, length)) |name| return .{ name, name };
    if (s.english(data)) return .{ "English text", plain };
    if (std.mem.find(u8, text, "\\rtf1") != null) return .{ "rich text format", "application/rtf" };
    if (starts(data, "MZ")) return .{ "MSDOS executable", "application/x-msdownload" };
    if (starts(data, "\x7fELF")) {
        const cpu = types.cpu(std.mem.readInt(u16, header[18..20], .little)) orelse types.cpu(std.mem.readInt(u16, header[18..20], .big)) orelse "unknown";
        return .{ try std.fmt.bufPrint(buf, "{s} ELF executable", .{cpu}), "application/x-elf-executable" };
    }
    var out = Io.Writer.fixed(buf);
    if (data.len < 100) try out.writeAll("short ");
    const binary = s.guess == .binary or (s.guess == .unicode and s.languageCount() >= 4);
    if (binary) try out.writeAll("binary") else switch (s.guess) {
        .ascii => try out.writeAll("Ascii"),
        .extended => try out.writeAll("extended ascii"),
        .latin => try out.writeAll("latin ascii"),
        .unicode => try s.languages(&out),
        .binary => unreachable,
    }
    return .{ out.buffered(), if (binary) octet else plain };
}

pub fn run(io: Io, _: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var mime = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |c| {
            if (c != 'm') {
                std.debug.print("usage: file [-m] [file...]\n", .{});
                return 1;
            }
            mime = true;
        }
    }
    var width: usize = 0;
    if (!mime or args.len > 1) for (args) |arg| {
        width = @max(width, runes(arg));
    };
    for (0..@max(1, args.len)) |i| {
        const path: Str = if (args.len == 0) "" else args[i];
        if (width != 0) {
            try out.print("{s}:", .{path});
            try out.splatByteAll(' ', width + 1 - runes(path));
        } else if (!mime and args.len == 0) try out.writeAll("stdin: ");
        if (args.len != 0) {
            if (Io.Dir.cwd().statFile(io, path, .{})) |info| {
                if (info.kind == .directory) {
                    try out.writeAll(if (mime) "text/directory\n" else "directory\n");
                    continue;
                }
            } else |_| {}
        }
        const input = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch {
            try out.writeAll("cannot open\n");
            continue;
        };
        defer if (args.len != 0) input.close(io);
        const length = input.length(io) catch 0;
        var data: [sample_size]u8 = undefined;
        const n = input.readStreaming(io, &.{&data}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => {
                try out.writeAll("cannot read\n");
                continue;
            },
        };
        const stats = Stats.init(data[0..n]);
        var buf: [6100]u8 = undefined;
        const result = try identify(io, path, length, data[0..n], &stats, &buf);
        try out.writeAll(if (mime) result[1] else result[0]);
        // Upstream omits the newline only for ELF MIME output.
        if (!mime or !std.mem.eql(u8, result[1], "application/x-elf-executable")) try out.writeByte('\n');
    }
    return 0;
}

test "classify file input without opening a path" {
    var buf: [256]u8 = undefined;
    for ([_]Str{ "GIF89a", "#!/bin/rc\n", "γειά", "Hello world!", "\x00\x00" }, [_]Str{ "GIF image", "rc executable file script", "short Greek text", "English text", "first block all null bytes" }) |data, expected| {
        const stats = Stats.init(data);
        const result = try identify(std.testing.io, "", data.len, data, &stats, &buf);
        try std.testing.expectEqualStrings(expected, result[0]);
    }
}

/// Return the MIME type detected from an in-memory file prefix.
pub fn mimeType(io: Io, path: Str, data: Str, buf: []u8) !Str {
    const prefix = data[0..@min(data.len, sample_size)];
    const stats = Stats.init(prefix);
    return (try identify(io, path, data.len, prefix, &stats, buf))[1];
}

test "Plan 9 subfonts need all three fields when their header fits the sample" {
    const t = std.testing;
    const image = "         k8           0           0           8           1 12345678";
    const font_data = image ++ "          1          12          10 ";
    try t.expectEqualStrings("plan 9 image", picture(image, image.len).?);
    for (12..36) |n| {
        const truncated = font_data[0 .. image.len + n];
        try t.expect(picture(truncated, truncated.len) == null);
    }
    try t.expectEqualStrings("subfont file", picture(font_data, font_data.len).?);
    const big = "         k8           0           0          80          80 ";
    try t.expectEqualStrings("subfont file", picture(big, 6500).?);
}
