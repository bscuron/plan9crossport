const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Key = []const u21;
const Options = struct {
    exact: bool = false,
    numeric: bool = false,
    fold: bool = false,
    directory: bool = false,
    interactive: bool = false,
    tab: u21 = '\t',

    fn canonical(o: Options, raw: Key, buf: []u21) Key {
        const latin = "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00\x00" ++ "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00y";
        var n: usize = 0;
        for (raw) |r| {
            if (r == 0 or r == o.tab) break;
            var c = r;
            if (r >= 0xc0 and r <= 0xff and latin[r - 0xc0] != 0) c = latin[r - 0xc0];
            if (o.directory and !(c == ' ' or c == '\t' or (c < 128 and std.ascii.isAlphanumeric(@intCast(c))))) continue;
            if (o.fold and c >= 'A' and c <= 'Z') c += 'a' - 'A';
            buf[n] = c;
            n += 1;
        }
        return buf[0..n];
    }

    fn compare(o: Options, key: Key, word: Key) std.math.Order {
        if (o.numeric) return Decimal.parse(key).order(Decimal.parse(word));
        if (!o.exact and std.mem.startsWith(u21, word, key)) return .eq;
        return std.mem.order(u21, key, word);
    }
};

// Compare decimal strings without losing precision or parsing exponents.
const Decimal = struct {
    negative: bool,
    whole: Key,
    fraction: Key,

    fn parse(text: Key) Decimal {
        var rest = std.mem.trimStart(u21, text, &.{ ' ', '\t', '\n', 11, 12, '\r' });
        const neg = rest.len != 0 and rest[0] == '-';
        if (neg) rest = rest[1..];
        var i: usize = 0;
        while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') i += 1;
        const whole = std.mem.trimStart(u21, rest[0..i], &.{'0'});
        if (i < rest.len and rest[i] == '.') i += 1;
        const start = i;
        while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') i += 1;
        const frac = std.mem.trimEnd(u21, rest[start..i], &.{'0'});
        return .{ .negative = neg and whole.len + frac.len != 0, .whole = whole, .fraction = frac };
    }

    fn order(a: Decimal, b: Decimal) std.math.Order {
        if (a.negative != b.negative) return if (a.negative) .lt else .gt;
        var result = std.math.order(a.whole.len, b.whole.len);
        if (result == .eq) result = std.mem.order(u21, a.whole, b.whole);
        if (result == .eq) result = std.mem.order(u21, a.fraction, b.fraction);
        return if (a.negative) result.invert() else result;
    }
};

fn readWord(input: *Io.Reader, buf: []u21) !?Key {
    for (buf, 0..) |*r, i| {
        const c = (try utf.read(input)) orelse return null;
        if (c.value == '\n') return std.mem.sliceTo(buf[0..i], 0);
        r.* = c.value;
    }
    std.debug.print("Look: word too long.  Bailing out.\n", .{});
    return null;
}

// Bio reads fresh 8192-byte blocks even when a rune straddles a block
// boundary. Keep the lookahead bytes separate here because a failed
// rewind discards everything through the end of the current block.
fn probeStream(input: *Io.Reader) !bool {
    var pending: [4]u8 = undefined;
    var n: usize = 0;
    var first = true;
    var count: usize = 0;
    while (count < 4000) {
        while (n == 0 or n < utf.required(pending[0])) {
            pending[n] = input.takeByte() catch |err| switch (err) {
                error.EndOfStream => return false,
                else => return err,
            };
            n += 1;
        }
        const r = utf.decode(pending[0..n]).?;
        if (r.value == '\n') {
            if (!first) return true;
            first = false;
        } else if (!first) count += 1;
        std.mem.copyForwards(u8, &pending, pending[r.width..n]);
        n -= r.width;
    }
    // Overlong probes leave Bio active, so the final scan can still
    // produce a match and can report the same long word again.
    std.debug.print("Look: word too long.  Bailing out.\n", .{});
    return true;
}

const Dictionary = struct {
    file: ?*Io.File.Reader = null,
    reader: *Io.Reader,

    fn endOffset(d: Dictionary) !?u64 {
        const f = d.file orelse return d.reader.end;
        // locate starts each query with Bseek(..., 0, 2). Refresh both
        // the search bounds and buffered data on the same open file.
        f.size = null;
        const size = f.getSize() catch |err| switch (err) {
            error.Streaming => return null,
            else => return err,
        };
        d.reader.tossBuffered();
        return size;
    }

    fn seek(d: Dictionary, offset: u64) !void {
        if (d.file) |f| try f.seekTo(offset) else d.reader.seek = @intCast(offset);
    }

    fn positionStream(d: Dictionary) !bool {
        const f = d.file.?;
        // A failed Bseek sets the base offset to -1. locate() probes
        // the second line and rewinds to offset zero, one byte into the
        // original buffer. A pipe cannot be rewound beyond that buffer.
        // Scan once instead of retrying a failed seek indefinitely.
        if (f.err != null) {
            std.debug.print("Bseek: unknown state 0\nBseek: unknown state 0\n", .{});
            return error.ReadFailed;
        }
        const base = f.pos;
        d.reader.seek = 0;
        d.reader.end = 0;
        if (!try probeStream(d.reader)) return false;
        // Outside the initial buffer Bseek drops unread bytes on a failed
        // rewind. The final scan starts with the next read from the pipe.
        d.reader.seek = if (f.pos - base > d.reader.end) d.reader.end else 1;
        return true;
    }

    fn lookup(d: Dictionary, o: Options, raw: Key, key: Key, out: *Io.Writer) !bool {
        var entry_buf: [4000]u21 = undefined;
        var word_buf: [4000]u21 = undefined;
        var lo: u64 = 0;
        const size = try d.endOffset();
        var hi = size orelse 0;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            try d.seek(mid);
            const skipped = d.reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            const next = mid + skipped;
            if (next >= hi) break;
            const entry = try readWord(d.reader, &entry_buf) orelse break;
            if (o.compare(key, o.canonical(entry, &word_buf)) == .gt) lo = next else hi = next;
        }
        if (size != null) {
            try d.seek(lo);
        } else {
            const ready = d.positionStream() catch |err| switch (err) {
                error.ReadFailed => {
                    // Bgetrune left the Bio stream inactive. Both Boffset
                    // and the final Bseek report that state to stderr.
                    std.debug.print("Boffset: unknown state 0\nBseek: unknown state 0\n", .{});
                    return false;
                },
                else => return err,
            };
            if (!ready) return false;
        }
        var found = false;
        while (try readWord(d.reader, &entry_buf)) |entry| {
            const word = o.canonical(entry, &word_buf);
            switch (o.compare(key, word)) {
                .lt => break,
                .gt => if (found) break else continue,
                .eq => {},
            }
            // look.c checks subsequent exact matches against the original key.
            if (!o.exact or std.mem.eql(u21, word, if (found) raw else key)) {
                for (entry) |r| try utf.write(out, r);
                try out.writeByte('\n');
            }
            found = true;
        }
        return found;
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, root: ?[]const u8, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var o = Options{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'f' => o.fold = true,
            'd' => o.directory = true,
            'x' => o.exact = true,
            'n' => o.numeric = true,
            'i' => o.interactive = true,
            't' => {
                const delim = if (next < arg.len) arg[next..] else blk: {
                    if (args.len == 0) return error.Usage;
                    const argval = args[0];
                    args = args[1..];
                    break :blk argval;
                };
                o.tab = if (utf.decode(delim)) |c| c.value else 0;
                break;
            },
            else => {
                // ARGC returns a rune, but lib9's %c emits its low byte.
                const byte: u8 = @truncate(utf.decode(arg[next - 1 ..]).?.value);
                std.debug.print("look: bad option {s}\nusage: look -[dfinx] [-t c] [string] [file]\n", .{if (byte < 128) @as([]const u8, &.{byte}) else ""});
                return 1;
            },
        };
    }
    if (args.len == 0) o.interactive = true;
    // torune in look.c has no bounds check on command-line arguments.
    // Size both copies from the UTF-8 byte count. A long query can still
    // have a short canonical form after -d filtering or a -t separator.
    const capacity = if (o.interactive) 50 else args[0].len;
    const raw = try alloc.alloc(u21, capacity);
    defer alloc.free(raw);
    const key_buf = try alloc.alloc(u21, capacity);
    defer alloc.free(key_buf);
    var n: usize = 0;
    if (!o.interactive) {
        var bytes: []const u8 = args[0];
        while (utf.decode(bytes)) |c| {
            raw[n] = c.value;
            n += 1;
            bytes = bytes[c.width..];
        }
        args = args[1..];
    }
    var buf: [8192]u8 = undefined;
    var file_reader: Io.File.Reader = undefined;
    var words = Io.Reader.fixed(@embedFile("data/words"));
    var d = Dictionary{ .reader = &words };
    defer if (d.file) |f| f.file.close(io);
    if (args.len == 0) {
        o.fold = true;
        o.directory = true;
    }
    const custom = if (args.len == 0 and root != null) try std.fs.path.join(alloc, &.{ root.?, "lib", "words" }) else null;
    defer if (custom) |p| alloc.free(p);
    const path: ?[]const u8 = if (args.len > 0) args[0] else custom;
    if (path) |name| {
        const file = Io.Dir.cwd().openFile(io, name, .{}) catch {
            std.debug.print("look: can't open {f}\n", .{utf.fmtString(name)});
            return 1;
        };
        file_reader = file.reader(io, &buf);
        d.file = &file_reader;
        d.reader = &file_reader.interface;
    }
    if (!o.interactive) return @intFromBool(!try d.lookup(o, raw[0..n], o.canonical(raw[0..n], key_buf), out));
    var stdin_buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &stdin_buf);
    while (try readWord(&input.interface, raw)) |query| {
        _ = try d.lookup(o, query, o.canonical(query, key_buf), out);
        try out.flush();
    }
    return 0;
}

test "look folds dictionary keys, handles numeric signs, and finds repeated prefixes" {
    var reader = Io.Reader.fixed("Àaa\na-b\nabacus\nb\n");
    const d = Dictionary{ .reader = &reader };
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const fold = Options{ .directory = true, .fold = true };
    const raw: Key = &.{ 'A', 'B' };
    var key_buf: [2]u21 = undefined;
    try std.testing.expect(try d.lookup(fold, raw, fold.canonical(raw, &key_buf), &out));
    try std.testing.expectEqualStrings("a-b\nabacus\n", out.buffered());
    const o = Options{ .numeric = true };
    try std.testing.expectEqual(.lt, o.compare(&.{ '-', '2' }, &.{ '-', '1' }));
    try std.testing.expectEqual(.eq, o.compare(&.{ '0', '2', '.', '0' }, &.{'2'}));
}
