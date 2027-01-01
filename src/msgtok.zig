// Execute the three pinned upas tokenization automata. Rune bit 16 marks
// a character immediately before end of line or end of input.
const std = @import("std");
const utf = @import("utf.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Words = std.mem.TokenIterator(u8, .any);
fn num(w: *Words) !usize {
    return std.fmt.parseInt(usize, w.next() orelse return error.BadDfa, 10);
}
const Case = struct { start: usize, next: usize };
const State = struct { final: bool, loop: bool, cases: []Case };
const Dfa = struct {
    start: [4]usize = undefined,
    states: []State,
    fn load(a: Alloc, w: *Words) !Dfa {
        if (!std.mem.eql(u8, w.next() orelse return error.BadDfa, "#") or !std.mem.eql(u8, w.next() orelse return error.BadDfa, "dreprog")) return error.BadDfa;
        const n = try num(w);
        const count = try num(w);
        if (n == 0 or n > 65536 or count > 1000000) return error.BadDfa;
        var d = Dfa{ .states = try a.alloc(State, n) };
        for (&d.start) |*i| {
            i.* = try num(w);
            if (i.* >= n) return error.BadDfa;
        }
        var cases = try a.alloc(Case, count);
        for (d.states) |*s| {
            s.final = try num(w) != 0;
            s.loop = try num(w) != 0;
            const len = try num(w);
            if (len == 0 or len > cases.len) return error.BadDfa;
            s.cases = cases[0..len];
            cases = cases[len..];
            for (s.cases) |*c| {
                c.* = .{ .start = try num(w), .next = try num(w) };
                if (c.next >= n) return error.BadDfa;
            }
            if (s.cases[0].start != 0) return error.BadDfa;
        }
        if (cases.len != 0) return error.BadDfa;
        return d;
    }
    fn match(d: Dfa, s: Str, bol: bool) usize {
        var i = d.start[@as(usize, @intFromBool(bol)) + if (s.len > 1 and s[1] == '\n') @as(usize, 2) else 0];
        var best: usize = 0;
        var pos: usize = 0;
        while (pos < s.len and s[pos] != 0) {
            const st = d.states[i];
            if (st.final) best = pos;
            if (st.loop) return if (st.final) s.len else best;
            const r = utf.decode(s[pos..]).?;
            pos += r.width;
            const value: usize = if (pos >= s.len or s[pos] == '\n' or s[pos] == 0) r.value | 0x10000 else r.value;
            var lo: usize = 0;
            var hi = st.cases.len;
            while (lo + 1 < hi) {
                const mid = (lo + hi) / 2;
                if (st.cases[mid].start <= value) lo = mid else hi = mid;
            }
            i = st.cases[lo].next;
        }
        return if (d.states[i].final) pos else best;
    }
};
fn stem(word: *[]u8) bool {
    if (word.len == 0 or word.*[0] == '*') return false;
    var i = std.mem.findScalar(u8, word.*, '*') orelse 0;
    while (i < word.len and !std.ascii.isAlphabetic(word.*[i])) i += 1;
    if (word.len - i < 2) return false;
    word.* = word.*[i..];
    var end = word.len;
    while (end > 0 and word.*[end - 1] < 128 and !std.ascii.isAlphabetic(word.*[end - 1])) end -= 1;
    if (end != 0 and end < word.len) {
        word.* = word.*[0..if (end + 1 < word.len) end + 1 else end];
        return true;
    }
    var changed = false;
    for (word.*[1..]) |*c| if (std.ascii.isUpper(c.*)) {
        c.* = std.ascii.toLower(c.*);
        changed = true;
    };
    if (changed) return true;
    if (std.ascii.isUpper(word.*[0])) {
        word.*[0] = std.ascii.toLower(word.*[0]);
        return true;
    }
    return false;
}
pub fn tokenize(a: Alloc, src: Str, program: Str, limit: usize, debug: bool, out: *Io.Writer) !void {
    var input = Io.Reader.fixed(src);
    try tokenizeReader(a, &input, program, limit, debug, out);
}

fn tokenizeReader(a: Alloc, input: *Io.Reader, program: Str, limit: usize, debug: bool, out: *Io.Writer) !void {
    var words = std.mem.tokenizeAny(u8, program, " \r\t\n");
    var dfa: [3]Dfa = undefined;
    for (&dfa) |*d| d.* = try Dfa.load(a, &words);
    var pos: usize = 0;
    var header = true;
    var tag: Str = "";
    var scratch = Io.Writer.Allocating.init(a);
    defer scratch.deinit();
    // Preserve the preceding byte for bol checks. The DFA treats the
    // window boundary as end of input, even in the middle of a word.
    var src: [1024]u8 = undefined;
    var end: usize = 0;
    var eof = false;
    while (true) {
        if (end - pos < 512 and !eof) {
            if (pos > 1) {
                end -= pos - 1;
                @memmove(src[0..end], src[pos - 1 ..][0..end]);
                pos = 1;
            }
            const n = try input.readSliceShort(src[end..]);
            eof = n == 0;
            end += n;
        }
        if (pos == end) break;
        if (src[pos] == 0) {
            pos += 1;
            continue;
        }
        const bol = pos == 0 or src[pos - 1] == '\n';
        const s = std.mem.sliceTo(src[pos..end], 0);
        if (header and pos != 0 and bol) {
            if (s[0] == '\n') header = false else {
                tag = "";
                for ([_]Str{ "From", "To", "Subject", "Return-Path" }) |name| {
                    if (s.len > name.len and s[name.len] == ':' and std.ascii.eqlIgnoreCase(s[0..name.len], name)) {
                        tag = name;
                        break;
                    }
                }
            }
        }
        const env = dfa[0].match(s, bol);
        const keyword = dfa[1].match(s, bol);
        const ignore = dfa[2].match(s, bol);
        var n = ignore;
        if (env >= keyword and env >= ignore) {
            try out.writeAll("*From*\n");
            header = true;
            n = env;
        } else if (ignore <= 1 and keyword >= ignore and keyword > 2 and keyword <= limit) {
            n = keyword;
            scratch.clearRetainingCapacity();
            if (tag.len > 0) try scratch.writer.print("{s}*", .{tag});
            try scratch.writer.writeAll(s[0..n]);
            var token = scratch.written();
            try utf.writeFmtString(out, token);
            try out.writeByte('\n');
            while (stem(&token)) {
                try out.writeAll("stem*");
                try utf.writeFmtString(out, token);
                try out.writeByte('\n');
            }
        }
        if (n == 0) return error.UnmatchedInput;
        if (debug) {
            var buf: [4096]u8 = undefined;
            const count = try @import("format.zig").snprint(&buf, "%.*s¦", &.{
                .{ .int = @intCast(utf.utfnlen(s, n)) }, .{ .str = s },
            });
            std.debug.print("{s}", .{buf[0..count]});
        }
        pos += n;
    }
}
pub const program_data = @embedFile("upas/classify.re");
fn usage() u8 {
    std.debug.print("usage: msgtok [-D] [-r /mail/lib/classify.re] [file]\n", .{});
    return 1;
}

pub fn run(io: Io, gpa: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var debug = false;
    var limit: usize = 20;
    var rest = args;
    while (rest.len != 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const arg = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |op, i| switch (op) {
            'D' => debug = true,
            'r', 'n' => {
                const value = if (i < arg.len) arg[i..] else blk: {
                    if (rest.len == 0) return usage();
                    const value = rest[0];
                    rest = rest[1..];
                    break :blk value;
                };
                // C calls buildre before ARGBEGIN. -r consumes an
                // argument but leaves the already loaded DFA in place.
                if (op == 'n') limit = @intCast(@max(0, @import("strtol.zig").atoi(value)));
                break;
            },
            else => return usage(),
        };
    }
    if (rest.len > 1) return usage();
    const errorText = @import("metadata.zig").errorText;
    const file = if (rest.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, rest[0], .{}) catch |err| {
        std.debug.print("msgtok: open {s}: {s}\n", .{ rest[0], errorText(err) });
        return 1;
    };
    defer if (rest.len != 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    tokenizeReader(arena.allocator(), &r.interface, program_data, limit, debug, out) catch |err| switch (err) {
        error.ReadFailed => {
            std.debug.print("msgtok: read error: {s}\n", .{errorText(r.err orelse error.InputOutput)});
            return 1;
        },
        else => return err,
    };
    return 0;
}
test "upas/msgtok reference fixture including tags, punctuation and case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var data = Io.Writer.Allocating.init(arena.allocator());
    try tokenize(arena.allocator(), "From abc Wed\nTo: bob\nSubject: FREE!!!\n\nHello World! 123\n", program_data, 20, false, &data.writer);
    try std.testing.expectEqualStrings("*From*\nabc\nWed\nstem*wed\nTo*bob\nSubject*Subject\nstem*subject\nSubject*FREE!!!\nstem*FREE!\nstem*FREE\nstem*Free\nstem*free\nSubject*Hello\nstem*hello\nSubject*World!\nstem*World\nstem*world\nSubject*123\n", data.written());
}

test "msgtok refills below half a window and preserves the preceding byte" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var input: [1413]u8 = @splat(' ');
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    for ([_]usize{ 512, 513 }) |start| {
        @memset(input[0..start], ' ');
        @memset(input[start..][0..900], 'a');
        output.clearRetainingCapacity();
        try tokenize(arena.allocator(), input[0 .. start + 900], program_data, 1000, false, &output.writer);
        var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
        try t.expectEqualStrings(input[start..][0..if (start == 512) @as(usize, 512) else 900], lines.next().?);
        if (start == 512) try t.expectEqualStrings(input[1024..1412], lines.next().?);
        try t.expect(lines.next() == null);
    }
}
