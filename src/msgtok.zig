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
    var words = std.mem.tokenizeAny(u8, program, " \r\t\n");
    var dfa: [3]Dfa = undefined;
    for (&dfa) |*d| d.* = try Dfa.load(a, &words);
    var pos: usize = 0;
    var header = true;
    var tag: Str = "";
    var scratch = Io.Writer.Allocating.init(a);
    while (pos < src.len) {
        if (src[pos] == 0) {
            pos += 1;
            continue;
        }
        const bol = pos == 0 or src[pos - 1] == '\n';
        const s = src[pos..@min(src.len, pos + 1024)];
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
            try out.print("{s}\n", .{token});
            while (stem(&token)) try out.print("stem*{s}\n", .{token});
        }
        if (n == 0) return error.UnmatchedInput;
        if (debug) std.debug.print("{s}¦", .{s[0..n]});
        pos += n;
    }
}
pub const program_data = @embedFile("upas/classify.re");
pub fn run(io: Io, gpa: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var debug = false;
    var limit: usize = 20;
    var program: Str = program_data;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        switch (args[i][1]) {
            'D' => debug = true,
            'r', 'n' => |op| {
                i += 1;
                if (i == args.len) return error.Usage;
                if (op == 'r') program = try Io.Dir.cwd().readFileAlloc(io, args[i], a, .unlimited) else limit = try std.fmt.parseInt(usize, args[i], 10);
            },
            else => return error.Usage,
        }
    }
    if (args.len - i > 1) return error.Usage;
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    const data = if (i == args.len) try r.interface.allocRemaining(a, .unlimited) else try Io.Dir.cwd().readFileAlloc(io, args[i], a, .unlimited);
    try tokenize(a, data, program, limit, debug, out);
    return 0;
}
test "upas/msgtok reference fixture including tags, punctuation and case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var data = Io.Writer.Allocating.init(arena.allocator());
    try tokenize(arena.allocator(), "From abc Wed\nTo: bob\nSubject: FREE!!!\n\nHello World! 123\n", program_data, 20, false, &data.writer);
    try std.testing.expectEqualStrings("*From*\nabc\nWed\nstem*wed\nTo*bob\nSubject*Subject\nstem*subject\nSubject*FREE!!!\nstem*FREE!\nstem*FREE\nstem*Free\nstem*free\nSubject*Hello\nstem*hello\nSubject*World!\nstem*World\nstem*world\nSubject*123\n", data.written());
}
