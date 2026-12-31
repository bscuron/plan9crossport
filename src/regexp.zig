// Thompson automaton for the expression syntax in regexp(7).
const std = @import("std");
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Options = struct {
    literal: bool = false,
    dot_newline: bool = false,
    // grep(1) accepts a literal leading dash and limits complements to
    // the Basic Multilingual Plane, unlike regexp(7) callers.
    grep: bool = false,
};

// Grep compares literals directly to input bytes. Keep invalid input
// outside the rune range for dot, classes and a genuine U+FFFD.
fn decode(bytes: Str, grep: bool) ?utf.Rune {
    const r = utf.decode(bytes) orelse return null;
    if (grep and r.width == 1 and r.value == 0xfffd)
        return .{ .value = @as(u21, utf.max + 1) + bytes[0], .width = 1 };
    return r;
}

pub const Span = struct { start: usize, end: usize };
pub const Match = Capture(128);

const FixedRunes = struct {
    buffer: []u21,
    used: usize = 0,
    fn writeAll(out: *FixedRunes, text: []const u21) error{}!void {
        const n = @min(text.len, out.buffer.len - out.used);
        @memcpy(out.buffer[out.used..][0..n], text[0..n]);
        out.used += n;
    }
};

fn Capture(comptime count: usize) type {
    return struct {
        groups: [count]?Span = @splat(null),

        pub fn substitute(m: *const @This(), input: Str, replacement: Str, out: *std.Io.Writer) !void {
            try m.expand(u8, input, replacement, out);
        }

        /// Expand captures from findRunes into a bounded destination.
        /// Reserve one rune for the trailing zero, as in rregsub.
        pub fn substituteRunes(m: *const @This(), input: []const u21, replacement: []const u21, dest: []u21) []u21 {
            if (dest.len == 0) return dest;
            var out = FixedRunes{ .buffer = dest[0 .. dest.len - 1] };
            m.expand(u21, input, std.mem.sliceTo(replacement, 0), &out) catch unreachable;
            dest[out.used] = 0;
            return dest[0..out.used];
        }

        fn expand(m: *const @This(), comptime T: type, input: []const T, replacement: []const T, out: anytype) !void {
            var i: usize = 0;
            while (i < replacement.len) : (i += 1) {
                const group: usize = switch (replacement[i]) {
                    '&' => 0,
                    '\\' => blk: {
                        i += 1;
                        if (i == replacement.len) return;
                        if (replacement[i] >= '0' and replacement[i] <= '9') break :blk replacement[i] - '0';
                        try out.writeAll(replacement[i..][0..1]);
                        continue;
                    },
                    else => {
                        try out.writeAll(replacement[i..][0..1]);
                        continue;
                    },
                };
                if (m.groups[group]) |s| try out.writeAll(input[s.start..s.end]);
            }
        }
    };
}

const Range = struct { lo: u21, hi: u21 };
const Class = struct { start: usize, end: usize, negated: bool };
const Op = union(enum) {
    char: u21,
    class: Class,
    dot,
    bol,
    eol,
    split: usize,
    open: usize,
    close: usize,
    jump,
    accept,
};
const Inst = struct { op: Op, next: usize = undefined };
const Fragment = struct { start: usize, tail: usize };
const ParseError = error{ InvalidPattern, TooManyGroups, OutOfMemory };

const Parser = struct {
    re: Regex,
    rest: Str,
    groups: usize = 0,
    message: Str = "bad regular expression",

    fn invalid(p: *Parser, message: Str) error{InvalidPattern} {
        p.message = message;
        return error.InvalidPattern;
    }

    fn emit(p: *Parser, op: Op) !usize {
        const pc = p.re.code.items.len;
        try p.re.code.append(p.re.alloc, .{ .op = op });
        return pc;
    }

    fn link(p: *Parser, pc: usize, dest: usize) void {
        p.re.code.items[pc].next = dest;
    }

    fn take(p: *Parser, c: u8) bool {
        if (p.rest.len == 0 or p.rest[0] != c) return false;
        p.rest = p.rest[1..];
        return true;
    }

    fn rune(p: *Parser) !u21 {
        _ = p.take('\\');
        const c = utf.decode(p.rest) orelse return error.InvalidPattern;
        p.rest = p.rest[c.width..];
        return c.value;
    }

    fn class(p: *Parser) !Op {
        errdefer {
            p.message = "malformed '[]'";
        }
        const negated = p.take('^');
        const start = p.re.ranges.items.len;
        while (!p.take(']')) {
            if (!p.re.options.grep and p.take('-')) return error.InvalidPattern;
            const lo = try p.rune();
            var hi = lo;
            if (p.take('-')) {
                if (p.rest.len != 0 and p.rest[0] == ']') {
                    if (!p.re.options.grep) return error.InvalidPattern;
                } else hi = try p.rune();
            }
            try p.re.ranges.append(p.re.alloc, .{ .lo = lo, .hi = hi });
        }
        return .{ .class = .{ .start = start, .end = p.re.ranges.items.len, .negated = negated } };
    }

    fn character(p: *Parser) !u21 {
        if (!p.re.options.grep) return p.rune();
        // grep.y returns one LCHAR per byte. A quantifier after a UTF-8
        // literal therefore applies only to its final byte.
        _ = p.take('\\');
        if (p.rest.len == 0) return error.InvalidPattern;
        const byte = p.rest[0];
        p.rest = p.rest[1..];
        return byte;
    }

    fn atom(p: *Parser) ParseError!Fragment {
        if (!p.re.options.literal and p.take('(')) {
            p.groups += 1;
            if (p.groups >= 128) {
                p.message = "too many subexpressions";
                return error.TooManyGroups;
            }
            const group = p.groups;
            const start = try p.emit(.{ .open = group });
            const inner = try p.expression();
            if (!p.take(')')) return p.invalid("unmatched left paren");
            const tail = try p.emit(.{ .close = group });
            p.link(start, inner.start);
            p.link(inner.tail, tail);
            return .{ .start = start, .tail = tail };
        }
        const op: Op = if (p.re.options.literal) .{ .char = try p.character() } else if (p.take('[')) try p.class() else if (p.take('^')) .bol else if (p.take('$')) .eol else if (p.take('.')) .dot else switch (p.rest[0]) {
            inline '*', '+', '?' => |op| return p.invalid("missing operand for " ++ &[_]u8{op}),
            else => .{ .char = try p.character() },
        };
        const pc = try p.emit(op);
        return .{ .start = pc, .tail = pc };
    }

    fn sequence(p: *Parser, after_bar: bool) ParseError!Fragment {
        var result: ?Fragment = null;
        while (p.rest.len != 0) {
            if (!p.re.options.literal and (p.rest[0] == ')' or p.rest[0] == '|')) break;
            var item = try p.atom();
            while (!p.re.options.literal and p.rest.len != 0) {
                const rep = p.rest[0];
                if (rep != '+' and rep != '*' and rep != '?') break;
                p.rest = p.rest[1..];
                const split = try p.emit(.{ .split = item.start });
                const tail = if (rep == '?') try p.emit(.jump) else split;
                if (rep == '?') p.link(split, tail);
                p.link(item.tail, tail);
                item = .{ .start = if (rep == '+') item.start else split, .tail = tail };
            }
            if (result) |left| {
                p.link(left.tail, item.start);
                item.start = left.start;
            }
            result = item;
        }
        if (result) |frag| return frag;
        if (p.rest.len != 0 and p.rest[0] == ')' and p.groups == 0)
            return p.invalid("unmatched right paren");
        if (after_bar or (p.rest.len != 0 and p.rest[0] == '|'))
            return p.invalid("missing operand for |");
        // A previous operand can satisfy the open parenthesis on the
        // Plan 9 operator stack. It then fails at the final balance check.
        if (p.re.code.items.len > p.groups)
            return p.invalid(if (p.rest.len == 0) "unmatched left paren" else "missing operand for ");
        return p.invalid("missing operand for (");
    }

    fn expression(p: *Parser) ParseError!Fragment {
        var left = try p.sequence(false);
        while (p.take('|')) {
            const right = try p.sequence(true);
            const split = try p.emit(.{ .split = left.start });
            p.link(split, right.start);
            const tail = try p.emit(.jump);
            p.link(left.tail, tail);
            p.link(right.tail, tail);
            left = .{ .start = split, .tail = tail };
        }
        return left;
    }
};

pub fn compile(alloc: Allocator, pattern: Str, options: Options) ParseError!Regex {
    var message: Str = undefined;
    return compileDiagnostic(alloc, pattern, options, &message);
}

/// Return the libregexp parser's diagnostic separately from the Zig error.
pub fn compileDiagnostic(alloc: Allocator, pattern: Str, options: Options, message: *Str) ParseError!Regex {
    return compileAt(alloc, pattern, options, message, null);
}

fn compileAt(alloc: Allocator, pattern: Str, options: Options, message: *Str, offset: ?*usize) ParseError!Regex {
    // nextc reads a dangling escape as the expression terminator.
    const escapes = pattern.len - std.mem.trimEnd(u8, pattern, "\\").len;
    const source = pattern[0 .. pattern.len - escapes % 2];
    var p = Parser{ .re = .{ .alloc = alloc, .options = options }, .rest = source };
    errdefer {
        message.* = p.message;
        if (offset) |at| at.* = source.len - p.rest.len;
    }
    errdefer p.re.deinit();
    if (source.len == 0) {
        p.re.start = try p.emit(.accept);
        return p.re;
    }
    const frag = try p.expression();
    if (p.rest.len != 0) return p.invalid("unmatched right paren");
    p.link(frag.tail, try p.emit(.accept));
    p.re.start = frag.start;
    return p.re;
}

pub const Regex = struct {
    alloc: Allocator,
    options: Options,
    code: std.ArrayList(Inst) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    start: usize = 0,

    pub fn deinit(re: *Regex) void {
        re.code.deinit(re.alloc);
        re.ranges.deinit(re.alloc);
    }

    fn contains(re: *const Regex, class: Class, c: u21) bool {
        if (class.negated and (c == '\n' or (re.options.grep and c > 0xffff))) return false;
        for (re.ranges.items[class.start..class.end]) |r| {
            if (r.lo <= c and c <= r.hi) return !class.negated;
        }
        return class.negated;
    }

    // Grep advances a byte at a time so searches can also start inside a
    // UTF-8 sequence. Dot and brackets still consume a whole valid rune.
    // Return the number of continuation bytes to skip on this thread.
    fn consume(re: *const Regex, op: Op, raw: u21, rune: utf.Rune) ?u3 {
        switch (op) {
            .char => |ch| return if (ch == (if (re.options.grep) raw else rune.value)) 0 else null,
            .dot => if ((!re.options.dot_newline and rune.value == '\n') or
                (re.options.grep and rune.value > 0xffff)) return null,
            .class => |cl| if (!re.contains(cl, rune.value)) return null,
            else => unreachable,
        }
        return if (re.options.grep) rune.width - 1 else 0;
    }

    /// Return byte offsets in the original UTF-8 input, preserving line anchors.
    pub fn find(re: *const Regex, input: Str, start: usize) !?Match {
        var work: Workspace(128) = .{};
        defer work.deinit(re.alloc);
        return work.search(re, u8, input, start);
    }

    /// Restrict matches to a byte range without introducing artificial
    /// line boundaries. Reverse searches choose the longest match ending
    /// furthest to the right, including matches that overlap.
    pub fn findWithin(re: *const Regex, input: Str, region: Span, reverse: bool) !?Match {
        var work: Workspace(128) = .{};
        defer work.deinit(re.alloc);
        return work.bounded(re, u8, input, region.start, @min(region.end, input.len), reverse, .normal);
    }

    /// Return rune offsets when searching a decoded buffer.
    pub fn findRunes(re: *const Regex, input: []const u21, start: usize) !?Match {
        var work: Workspace(128) = .{};
        defer work.deinit(re.alloc);
        return work.search(re, u21, input, start);
    }
};

/// Editors need only the whole match and backreferences 1 through 9.
/// Retain the thread queues for the next substitution or line.
pub const EditorMatcher = struct {
    re: Regex,
    work: Workspace(10) = .{},

    pub fn init(a: Allocator, source: Str, options: Options) !EditorMatcher {
        return .{ .re = try compile(a, source, options) };
    }
    pub fn deinit(m: *EditorMatcher) void {
        m.work.deinit(m.re.alloc);
        m.re.deinit();
    }
    pub fn find(m: *EditorMatcher, input: Str, start: usize) !?Capture(10) {
        return m.work.search(&m.re, u8, input, start);
    }

    /// sam's text commands search a range of the original document. A
    /// newline is required for $, and a match may start at the limit only
    /// when the search starts there too. Keep the queues across iterations.
    pub fn findSam(m: *EditorMatcher, input: Str, region: Span) !?Capture(10) {
        return m.work.bounded(&m.re, u8, input, region.start, @min(region.end, input.len), false, .sam_text);
    }
    pub fn findAddress(m: *EditorMatcher, input: Str, region: Span, reverse: bool, acme: bool) !?Span {
        const match = (try m.work.bounded(&m.re, u8, input, region.start, @min(region.end, input.len), reverse, if (acme) .normal else .sam_address)) orelse return null;
        return match.groups[0];
    }
};

const Bounds = enum { normal, sam_text, sam_address };
fn Workspace(comptime groups: usize) type {
    return struct {
        const State = Capture(groups);
        const Thread = struct { pc: usize, match: State, skip: u3 = 0 };
        current: std.ArrayList(Thread) = .empty,
        next: std.ArrayList(Thread) = .empty,
        visited: []usize = &.{},

        fn deinit(work: *@This(), alloc: Allocator) void {
            work.current.deinit(alloc);
            work.next.deinit(alloc);
            alloc.free(work.visited);
        }

        fn search(work: *@This(), re: *const Regex, comptime T: type, input: []const T, start: usize) !?State {
            return work.bounded(re, T, input, start, input.len, false, .normal);
        }
        fn bounded(work: *@This(), re: *const Regex, comptime T: type, input: []const T, start: usize, end: usize, reverse: bool, mode: Bounds) !?State {
            const alloc = re.alloc;
            const current = &work.current;
            const next = &work.next;
            current.clearRetainingCapacity();
            next.clearRetainingCapacity();
            if (work.visited.len == 0) work.visited = try alloc.alloc(usize, re.code.items.len);
            const visited = work.visited;
            @memset(visited, std.math.maxInt(usize));
            var best: ?State = null;
            var pos = start;
            while (pos <= end) {
                const rune: ?utf.Rune = if (pos == input.len) null else if (T == u8) decode(input[pos..], re.options.grep) else .{ .value = input[pos], .width = 1 };
                const c = if (rune) |r| r.value else 0;
                // In sam's address machine, forward starts are before EOF
                // and reverse starts are after BOF. A reverse search runs
                // the forward machine and compares match ends at acceptance.
                const can_start = switch (mode) {
                    .normal => true,
                    .sam_text => pos < end or start == end,
                    .sam_address => reverse or pos < end,
                };
                if ((reverse or best == null) and can_start) {
                    var initial = State{};
                    initial.groups[0] = .{ .start = pos, .end = pos };
                    try current.append(alloc, .{ .pc = re.start, .match = initial });
                }
                // Earlier starting positions run first. A second visit to the
                // same instruction cannot improve its future match.
                std.mem.reverse(Thread, current.items);
                while (current.pop()) |thread| {
                    var t = thread;
                    if (t.skip != 0) {
                        t.skip -= 1;
                        try next.append(alloc, t);
                        continue;
                    }
                    while (visited[t.pc] != pos) {
                        visited[t.pc] = pos;
                        const inst = re.code.items[t.pc];
                        t.pc = inst.next;
                        switch (inst.op) {
                            .char, .class, .dot => {
                                if (rune == null) break;
                                t.skip = re.consume(inst.op, input[pos], rune.?) orelse break;
                                try next.append(alloc, t);
                                break;
                            },
                            .bol => if (pos != 0 and input[pos - 1] != '\n') break,
                            .eol => if (((mode != .normal and !reverse) or rune != null) and c != '\n') break,
                            .jump => {},
                            .split => |other| try current.append(alloc, .{ .pc = other, .match = t.match }),
                            .open => |i| {
                                if (i < groups) t.match.groups[i] = .{ .start = pos, .end = pos };
                            },
                            .close => |i| {
                                if (i < groups) t.match.groups[i].?.end = pos;
                            },
                            .accept => {
                                if (mode == .sam_address and reverse and pos == 0) break;
                                t.match.groups[0].?.end = pos;
                                const s = t.match.groups[0].?;
                                if (best) |*prior| {
                                    const old = prior.groups[0].?;
                                    const improves = if (reverse) pos > old.end or (pos == old.end and s.start < old.start) else s.start < old.start or (s.start == old.start and pos > old.end);
                                    if (improves) best = t.match;
                                } else best = t.match;
                                break;
                            },
                        }
                    }
                }
                if (rune == null or (!reverse and best != null and next.items.len == 0)) break;
                std.mem.swap(std.ArrayList(Thread), current, next);
                pos += if (re.options.grep) 1 else rune.?.width;
            }
            return best;
        }
    };
}

test "leftmost longest, captures and substitution" {
    var re = try compile(std.testing.allocator, "(ab|a)([0-9]+)?", .{});
    defer re.deinit();
    const input = "日ab123a";
    const m = (try re.find(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 3, .end = 8 }, m.groups[0].?);
    var buf: [80]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try m.substitute(input, "\\2-\\1-&-\\&", &out);
    try std.testing.expectEqualStrings("123-ab-ab123-&", out.buffered());
}

test "rune ranges, newline exclusion, offset anchors and nullable loops" {
    var re = try compile(std.testing.allocator, "^([α-ω]+)[^x]*$", .{});
    defer re.deinit();
    const m = (try re.findRunes(&.{ 'α', '\n', 'β', 'γ', 'a', '\n' }, 1)).?;
    try std.testing.expectEqual(Span{ .start = 2, .end = 5 }, m.groups[0].?);
    var loop = try compile(std.testing.allocator, "(a?)*", .{});
    defer loop.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 3 }, (try loop.find("aaab", 0)).?.groups[0].?);
}

test "invalid expressions clean up partial programs" {
    for ([_]Str{ "(", "x)", "[a-]", "[a-z", "a|", "*ab" }) |pattern| {
        try std.testing.expectError(error.InvalidPattern, compile(std.testing.allocator, pattern, .{}));
    }
}

/// Reusable workspace for repeated searches that don't need captures.
pub const Matcher = struct {
    const State = struct { pc: usize, start: usize, skip: u3 = 0 };
    re: Regex,
    visited: []usize,
    active: std.ArrayList(State) = .empty,
    next: std.ArrayList(State) = .empty,

    pub fn init(alloc: Allocator, pattern: Str, options: Options) !Matcher {
        return initAt(alloc, pattern, options, null);
    }

    /// On a parse error, report the byte offset of the next token. Grep
    /// uses this to distinguish a bad token from a missing final operand.
    pub fn initAt(alloc: Allocator, pattern: Str, options: Options, offset: ?*usize) !Matcher {
        var message: Str = undefined;
        var re = try compileAt(alloc, pattern, options, &message, offset);
        errdefer re.deinit();
        return .{ .re = re, .visited = try alloc.alloc(usize, re.code.items.len) };
    }

    pub fn deinit(m: *Matcher) void {
        const alloc = m.re.alloc;
        m.active.deinit(alloc);
        m.next.deinit(alloc);
        alloc.free(m.visited);
        m.re.deinit();
    }

    pub fn matches(m: *Matcher, input: Str) !bool {
        return try m.search(input, 0, true) != null;
    }

    /// Leftmost longest span, without storing captures on every thread.
    pub fn find(m: *Matcher, input: Str, offset: usize) !?Span {
        return m.search(input, offset, false);
    }

    fn search(m: *Matcher, input: Str, offset: usize, comptime first: bool) !?Span {
        if (offset > input.len) return null;
        const alloc = m.re.alloc;
        var best: ?Span = null;
        @memset(m.visited, std.math.maxInt(usize));
        m.active.clearRetainingCapacity();
        m.next.clearRetainingCapacity();
        var pos = offset;
        while (true) {
            const rune = decode(input[pos..], m.re.options.grep);
            const c = if (rune) |r| r.value else 0;
            if (best == null) try m.active.append(alloc, .{ .pc = m.re.start, .start = pos });
            // Earlier starts must visit each instruction before later ones.
            if (!first) std.mem.reverse(State, m.active.items);
            while (m.active.pop()) |start| {
                if (start.skip != 0) {
                    try m.next.append(alloc, .{ .pc = start.pc, .start = start.start, .skip = start.skip - 1 });
                    continue;
                }
                var pc = start.pc;
                while (m.visited[pc] != pos) {
                    m.visited[pc] = pos;
                    const inst = m.re.code.items[pc];
                    switch (inst.op) {
                        .accept => {
                            const span: Span = .{ .start = start.start, .end = pos };
                            if (first) return span;
                            if (best == null or span.start <= best.?.start) best = span;
                            break;
                        },
                        .open, .close, .jump => {},
                        .split => |other| try m.active.append(alloc, .{ .pc = other, .start = start.start }),
                        .bol => if (pos != 0 and input[pos - 1] != '\n') break,
                        .eol => if (rune != null and c != '\n') break,
                        else => {
                            if (rune == null) break;
                            const skip = m.re.consume(inst.op, input[pos], rune.?) orelse break;
                            try m.next.append(alloc, .{ .pc = inst.next, .start = start.start, .skip = skip });
                            break;
                        },
                    }
                    pc = inst.next;
                }
            }
            if (rune == null or (best != null and m.next.items.len == 0)) return best;
            std.mem.swap(std.ArrayList(State), &m.active, &m.next);
            pos += if (m.re.options.grep) 1 else rune.?.width;
        }
    }
};

test "reusable matcher resets both pending and visited states" {
    var matcher = try Matcher.init(std.testing.allocator, "a+b|^日.$", .{});
    defer matcher.deinit();
    for ([_]Str{ "aab", "nothing", "日a", "日" }, [_]bool{ true, false, true, false }) |s, expected| {
        try std.testing.expectEqual(expected, try matcher.matches(s));
    }
}

test "span-only execution agrees with capture search after offset and reuse" {
    for ([_]Str{ "(a|aa)+", "ab|a.*b", "(a?)*", "日|b+", "^a|b$" }) |pattern| {
        var m = try Matcher.init(std.testing.allocator, pattern, .{});
        defer m.deinit();
        const input = "aaabbb日ab\nab";
        for (0..input.len + 2) |i| {
            const expected = try m.re.find(input, i);
            try std.testing.expectEqual(if (expected) |v| v.groups[0] else null, try m.find(input, i));
        }
    }
}

test "editor matcher reuses capture threads and ignores groups over nine" {
    var editor = try EditorMatcher.init(std.testing.allocator, "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)+", .{});
    defer editor.deinit();
    for (0..3) |_| {
        try std.testing.expect(try editor.find("absent", 0) == null);
        const m = (try editor.find("..abcdefghijj", 0)).?;
        try std.testing.expectEqual(Span{ .start = 2, .end = 13 }, m.groups[0].?);
        try std.testing.expectEqual(Span{ .start = 10, .end = 11 }, m.groups[9].?);
    }
}

test "rune substitution handles captured spans, missing groups, escapes and bounded destinations" {
    var re = try compile(std.testing.allocator, "(λ+)(界)", .{});
    defer re.deinit();
    const input = &[_]u21{ 'x', 'λ', 'λ', '界', 'x' };
    const m = (try re.findRunes(input, 0)).?;
    const replacement = &[_]u21{ '\\', '2', '\\', '9', '\\', '&', '\\', '1', '&', '\\', '\\', '\\' };
    var buf: [16]u21 = undefined;
    try std.testing.expectEqualSlices(u21, &.{ '界', '&', 'λ', 'λ', 'λ', 'λ', '界', '\\' }, m.substituteRunes(input, replacement, &buf));
    try std.testing.expectEqual(0, buf[8]);
    try std.testing.expectEqualSlices(u21, &.{ 'λ', 'λ' }, m.substituteRunes(input, &.{ '\\', '0' }, buf[0..3]));
    try std.testing.expectEqual(0, buf[2]);
    try std.testing.expectEqual(0, m.substituteRunes(input, replacement, buf[0..0]).len);
    try std.testing.expectEqualSlices(u21, &.{'λ'}, m.substituteRunes(input, &.{ 'λ', 0, 'x' }, &buf));
}

test "regcomp accepts empty expressions and consumes a final escape as end" {
    for ([_]Str{ "", "\\" }) |pattern| {
        var re = try compile(std.testing.allocator, pattern, .{});
        defer re.deinit();
        const hit = (try re.find("ab", 1)).?;
        try std.testing.expectEqual(Span{ .start = 1, .end = 1 }, hit.groups[0].?);
    }
    var re = try compile(std.testing.allocator, "\\\\", .{});
    defer re.deinit();
    try std.testing.expect((try re.find("ab", 0)) == null);
    try std.testing.expect((try re.find("a\\b", 0)) != null);
}

test "grep distinguishes a malformed byte from a replacement rune" {
    const t = std.testing;
    for ([_]bool{ false, true }) |grep| {
        var re = try compile(t.allocator, "�", .{ .grep = grep });
        defer re.deinit();
        try t.expectEqual(!grep, try re.find("\xff", 0) != null);
        try t.expect(try re.find("�", 0) != null);
    }
    var m = try Matcher.init(t.allocator, "\xff", .{ .grep = true });
    defer m.deinit();
    try t.expect(try m.matches("\xff"));
    try t.expect(!try m.matches("\xfe"));
    try t.expect(!try m.matches("�"));
}

test "grep repeats literal bytes and whole classes" {
    const t = std.testing;
    const Case = struct { pattern: Str, input: Str, span: ?Span };
    for ([_]Case{
        .{ .pattern = "^é+$", .input = "éé", .span = null },
        .{ .pattern = "^é+$", .input = "é\xa9", .span = .{ .start = 0, .end = 3 } },
        .{ .pattern = "^é?$", .input = "\xc3", .span = .{ .start = 0, .end = 1 } },
        .{ .pattern = "\xa9", .input = "é", .span = .{ .start = 1, .end = 2 } },
        .{ .pattern = "^(é)+$", .input = "éé", .span = .{ .start = 0, .end = 4 } },
        .{ .pattern = "^[日]+.$", .input = "日日é", .span = .{ .start = 0, .end = 8 } },
        .{ .pattern = "^(.|é)+$", .input = "é日é", .span = .{ .start = 0, .end = 7 } },
    }) |case| {
        var m = try Matcher.init(t.allocator, case.pattern, .{ .grep = true });
        defer m.deinit();
        try t.expectEqual(case.span, try m.find(case.input, 0));
        const hit = try m.re.find(case.input, 0);
        try t.expectEqual(case.span, if (hit) |match| match.groups[0] else null);
    }
}
