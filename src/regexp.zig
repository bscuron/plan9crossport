// Thompson automaton for the expression syntax in regexp(7).
const std = @import("std");
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Options = struct {
    // Use libregexp's C-string syntax and class limits without imposing
    // those limits on the editor and grep dialects.
    libregexp: bool = false,
    // Follow regexec1's line-start scan when no threads remain.
    libregexp_bol_scan: bool = false,
    literal: bool = false,
    dot_newline: bool = false,
    // grep(1) accepts a literal leading dash and limits complements to
    // the Basic Multilingual Plane, unlike regexp(7) callers.
    grep: bool = false,
    grep_continuation: bool = false,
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

fn FixedBuffer(comptime T: type) type {
    return struct {
        buffer: []T,
        used: usize = 0,
        fn writeAll(out: *@This(), text: []const T) error{}!void {
            const n = @min(text.len, out.buffer.len - out.used);
            @memcpy(out.buffer[out.used..][0..n], text[0..n]);
            out.used += n;
        }
    };
}

fn Capture(comptime count: usize) type {
    return struct {
        groups: [count]?Span = @splat(null),

        pub fn substitute(m: *const @This(), input: Str, replacement: Str, out: *std.Io.Writer) !void {
            try expand(u8, input, replacement, &m.groups, out);
        }

        /// Expand captures from findRunes into a bounded destination.
        /// Reserve one rune for the trailing zero, as in rregsub.
        pub fn substituteRunes(m: *const @This(), input: []const u21, replacement: []const u21, dest: []u21) []u21 {
            return rregsub(input, replacement, dest, &m.groups);
        }
    };
}

fn expand(comptime T: type, input: []const T, replacement: []const T, captures: []const ?Span, out: anytype) !void {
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
        if (group < captures.len) {
            if (captures[group]) |span| try out.writeAll(input[span.start..span.end]);
        }
    }
}

fn boundedSub(comptime T: type, input: []const T, replacement: []const T, dest: []T, captures: []const ?Span) []T {
    if (dest.len == 0) return dest;
    var out = FixedBuffer(T){ .buffer = dest[0 .. dest.len - 1] };
    expand(T, input, std.mem.sliceTo(replacement, 0), captures, &out) catch unreachable;
    dest[out.used] = 0;
    return dest[0..out.used];
}

/// As in regsub, byte truncation may split a UTF-8 sequence.
pub fn regsub(input: Str, replacement: Str, dest: []u8, captures: []const ?Span) []u8 {
    return boundedSub(u8, input, replacement, dest, captures);
}

/// The destination slice counts runes, including the final zero.
pub fn rregsub(input: []const u21, replacement: []const u21, dest: []u21, captures: []const ?Span) []u21 {
    return boundedSub(u21, input, replacement, dest, captures);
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
const ParseError = error{ InvalidPattern, TooManyGroups, OutOfMemory, GrepClassTooLong, GrepClassLength, GrepStackOverflow };

const Parser = struct {
    re: Regex,
    rest: Str,
    groups: usize = 0,
    classes: usize = 0,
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

    fn libClass(p: *Parser) !Op {
        if (p.classes == 128) return p.invalid("too many character classes; increase Reprog.class size");
        p.classes += 1;
        const negated = p.take('^');
        const ranges = &p.re.ranges;
        const start = ranges.items.len;
        // A negated class starts with an implicit newline span. Each
        // unquoted dash replaces the previous span's upper endpoint.
        if (negated) try ranges.append(p.re.alloc, .{ .lo = '\n', .hi = '\n' });
        while (!p.take(']')) {
            const dash = p.take('-');
            if (dash and (ranges.items.len == start or std.mem.startsWith(u8, p.rest, "]")))
                return p.invalid("malformed '[]'");
            const c = p.rune() catch return p.invalid("malformed '[]'");
            if (dash) {
                ranges.items[ranges.items.len - 1].hi = c;
            } else {
                if (ranges.items.len - start == 31)
                    return p.invalid("char class too large; increase Reclass.spans size");
                try ranges.append(p.re.alloc, .{ .lo = c, .hi = c });
            }
        }
        return .{ .class = .{ .start = start, .end = ranges.items.len, .negated = negated } };
    }

    // grep/comp.c splits at the one- and two-byte UTF boundaries,
    // then at partial 64- and 4096-rune pages. A remaining span that
    // crosses U+10000 has different endpoint lengths and is rejected.
    fn grepRange(lo: u21, hi: u21) ParseError!Range {
        if (lo > hi) {
            // rclass represents an empty span with the raw byte 0xff.
            const raw_ff = utf.max + 1 + 0xff;
            return .{ .lo = raw_ff, .hi = raw_ff };
        }
        var low = @max(lo, 0x800);
        var high = hi;
        for ([_]u21{ 0x3f, 0xfff }) |mask| {
            if (low >= 0x10000 or high < 0x10000) break;
            if (low & mask != 0) low = (low | mask) + 1;
            if (high & mask != mask) high = (high & ~mask) - 1;
        }
        if (low < 0x10000 and high >= 0x10000) return error.GrepClassLength;
        return .{ .lo = lo, .hi = hi };
    }

    // rclass splits off partial 4096-rune pages, then compares each
    // UTF-8 byte independently. Across four-byte lead bytes this repeats
    // the same second-byte range for every lead, even when it is empty.
    fn grepPages(p: *Parser, start: usize) !void {
        const ranges = &p.re.ranges;
        const page = 0x1000;
        const lead = 0x40000;
        var index = ranges.items.len;
        while (index > start) {
            index -= 1;
            const r = ranges.items[index];
            if (r.hi < lead or r.lo == r.hi) continue;
            const low = std.mem.alignForward(u21, r.lo, page);
            const end = std.mem.alignBackward(u21, r.hi + 1, page);
            if (low >= end or low / lead == (end - 1) / lead) continue;

            _ = ranges.swapRemove(index);
            if (low > r.lo) try ranges.append(p.re.alloc, .{ .lo = r.lo, .hi = low - 1 });
            if (end <= r.hi) try ranges.append(p.re.alloc, .{ .lo = end, .hi = r.hi });
            const first = low % lead;
            const last = (end - 1) % lead;
            if (first > last) continue;
            var base = low - first;
            while (base < end) : (base += lead) {
                try ranges.append(p.re.alloc, .{ .lo = base + first, .hi = base + last });
            }
        }
    }

    fn rangeLess(_: void, a: Range, b: Range) bool {
        return a.lo < b.lo or (a.lo == b.lo and a.hi < b.hi);
    }

    fn grepClass(p: *Parser, start: usize, negated: bool) !Op {
        const ranges = &p.re.ranges;
        const items = ranges.items[start..];
        std.mem.sort(Range, items, {}, rangeLess);
        var count: usize = 0;
        for (items) |r| {
            if (count != 0 and r.lo > r.hi) continue;
            if (count != 0 and items[count - 1].hi >= r.lo) {
                items[count - 1].hi = @max(items[count - 1].hi, r.hi);
            } else {
                items[count] = r;
                count += 1;
            }
        }
        ranges.items.len = start + count;
        var low: u21 = 0;
        for (items[0..count]) |*r| {
            const next = r.hi + 1;
            r.* = if (negated and r.lo == 0) try grepRange(1, 0) else if (negated) try grepRange(low, r.lo - 1) else try grepRange(r.lo, r.hi);
            low = next;
        }
        if (negated) try ranges.append(p.re.alloc, try grepRange(low, 0xffff));
        try p.grepPages(start);
        return .{ .class = .{ .start = start, .end = ranges.items.len, .negated = false } };
    }

    fn class(p: *Parser) !Op {
        if (p.re.options.libregexp) return p.libClass();
        errdefer {
            p.message = "malformed '[]'";
        }
        const negated = p.take('^');
        const start = p.re.ranges.items.len;
        if (p.re.options.grep) {
            // The lexer reserves five bytes and inserts ^ followed by
            // a newline-to-newline range for a negated class.
            const limit: usize = if (negated) 16379 - 4 else 16379;
            var i: usize = 0;
            while (i < p.rest.len and p.rest[i] != ']' and i < limit) : (i += 1) {
                if (p.rest[i] == '\\' and i + 1 < p.rest.len) i += 1;
            }
            if (i >= limit) return error.GrepClassTooLong;
            if (negated) try p.re.ranges.append(p.re.alloc, .{ .lo = '\n', .hi = '\n' });
        }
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
        if (p.re.options.grep) return p.grepClass(start, negated);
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

    fn newGroup(p: *Parser) !void {
        p.groups += 1;
        if (p.groups >= 128) {
            p.message = "too many subexpressions";
            return error.TooManyGroups;
        }
    }

    fn repeat(p: *Parser, item: Fragment, rep: u8) !Fragment {
        const split = try p.emit(.{ .split = item.start });
        const tail = if (rep == '?') try p.emit(.jump) else split;
        if (rep == '?') p.link(split, tail);
        p.link(item.tail, tail);
        return .{ .start = if (rep == '+') item.start else split, .tail = tail };
    }

    fn either(p: *Parser, left: Fragment, right: Fragment) !Fragment {
        const split = try p.emit(.{ .split = left.start });
        p.link(split, right.start);
        const tail = try p.emit(.jump);
        p.link(left.tail, tail);
        p.link(right.tail, tail);
        return .{ .start = split, .tail = tail };
    }

    // grep.y uses a 150-entry yacc stack, including its initial state.
    // A group does not claim a capture slot. Only pending grammar
    // symbols (including an earlier operand and '|') count toward depth.
    fn checkStack(p: *Parser, depth: usize) ParseError!void {
        if (p.re.options.grep and depth >= 150) return error.GrepStackOverflow;
    }

    fn atom(p: *Parser, depth: usize) ParseError!Fragment {
        try p.checkStack(depth + 1);
        if (!p.re.options.literal and p.take('(')) {
            if (p.re.options.grep) {
                const inner = try p.expression(depth + 1);
                if (!p.take(')')) return p.invalid("unmatched left paren");
                try p.checkStack(depth + 3);
                return inner;
            }
            try p.newGroup();
            const group = p.groups;
            const start = try p.emit(.{ .open = group });
            const inner = try p.expression(0);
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

    fn sequence(p: *Parser, depth: usize, after_bar: bool) ParseError!Fragment {
        var result: ?Fragment = null;
        while (p.rest.len != 0) {
            if (!p.re.options.literal and (p.rest[0] == ')' or p.rest[0] == '|')) break;
            const pending = depth + @as(usize, @intFromBool(result != null));
            var item = try p.atom(pending);
            while (!p.re.options.literal and p.rest.len != 0) {
                const rep = p.rest[0];
                if (rep != '+' and rep != '*' and rep != '?') break;
                p.rest = p.rest[1..];
                try p.checkStack(pending + 2);
                item = try p.repeat(item, rep);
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

    fn expression(p: *Parser, depth: usize) ParseError!Fragment {
        var left = try p.sequence(depth, false);
        while (p.take('|')) {
            try p.checkStack(depth + 2);
            const right = try p.sequence(depth + 2, true);
            left = try p.either(left, right);
        }
        return left;
    }
};

// libregexp's operator stack includes the initial low-priority marker.
// Implicit concatenation, alternation and pending quantifiers all consume
// slots, so a parenthesis depth limit alone misses valid diagnostics.
const LibParser = struct {
    const Operator = enum { sentinel, finish, close, open, either, concat, star, plus, optional };
    const Pending = struct { op: Operator, group: usize = 0 };
    p: *Parser,
    operators: [20]Pending = undefined,
    operands: [20]Fragment = undefined,
    nops: usize = 0,
    nargs: usize = 0,
    depth: usize = 0,
    last_operand: bool = false,

    fn push(s: *LibParser, op: Operator) !void {
        if (s.nops == s.operators.len) return s.p.invalid("can't happen: operator stack overflow");
        s.operators[s.nops] = .{ .op = op, .group = s.p.groups };
        s.nops += 1;
    }

    fn operand(s: *LibParser, item: Fragment) !void {
        if (s.last_operand) try s.concat();
        if (s.nargs == s.operands.len) return s.p.invalid("can't happen: operand stack overflow");
        s.operands[s.nargs] = item;
        s.nargs += 1;
        s.last_operand = true;
    }

    fn concat(s: *LibParser) !void {
        try s.reduce(.concat);
        try s.push(.concat);
    }

    fn reduce(s: *LibParser, until: Operator) !void {
        const p = s.p;
        while (@backingInt(s.operators[s.nops - 1].op) >= @backingInt(until)) {
            s.nops -= 1;
            const pending = s.operators[s.nops];
            const binary = pending.op == .either or pending.op == .concat;
            if (s.nargs < 1 + @as(usize, @intFromBool(binary))) return p.invalid(switch (pending.op) {
                .open => "missing operand for (",
                .either => "missing operand for |",
                .concat => "missing operand for ",
                .star => "missing operand for *",
                .plus => "missing operand for +",
                .optional => "missing operand for ?",
                else => unreachable,
            });
            const rhs = s.operands[s.nargs - 1];
            if (binary) s.nargs -= 1;
            const lhs = &s.operands[s.nargs - 1];
            switch (pending.op) {
                .open => {
                    const start = try p.emit(.{ .open = pending.group });
                    const tail = try p.emit(.{ .close = pending.group });
                    p.link(start, rhs.start);
                    p.link(rhs.tail, tail);
                    lhs.* = .{ .start = start, .tail = tail };
                    return;
                },
                .either => lhs.* = try p.either(lhs.*, rhs),
                .concat => {
                    p.link(lhs.tail, rhs.start);
                    lhs.tail = rhs.tail;
                },
                .star => lhs.* = try p.repeat(rhs, '*'),
                .plus => lhs.* = try p.repeat(rhs, '+'),
                .optional => lhs.* = try p.repeat(rhs, '?'),
                else => unreachable,
            }
        }
    }

    fn compileExpression(s: *LibParser) ParseError!usize {
        const p = s.p;
        try s.push(.sentinel);
        while (p.rest.len != 0) {
            const token: ?Operator = if (p.re.options.literal) null else switch (p.rest[0]) {
                '(' => .open,
                ')' => .close,
                '|' => .either,
                '*' => .star,
                '+' => .plus,
                '?' => .optional,
                else => null,
            };
            const op = token orelse {
                try s.operand(try p.atom(0));
                continue;
            };
            p.rest = p.rest[1..];
            if (op == .open) {
                try p.newGroup();
                s.depth += 1;
                if (s.last_operand) try s.concat();
            } else {
                if (op == .close) {
                    if (s.depth == 0) return p.invalid("unmatched right paren");
                    s.depth -= 1;
                }
                try s.reduce(op);
            }
            if (op != .close) try s.push(op);
            s.last_operand = op != .open and op != .either;
        }
        // The end instruction is itself an operand in regcomp.c.
        try s.reduce(.finish);
        const end = try p.emit(.accept);
        try s.operand(.{ .start = end, .tail = end });
        try s.reduce(.finish);
        if (s.depth != 0) return p.invalid("unmatched left paren");
        return s.operands[s.nargs - 1].start;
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
    const text = if (options.libregexp) std.mem.sliceTo(pattern, 0) else pattern;
    const escapes = text.len - std.mem.trimEnd(u8, text, "\\").len;
    const source = text[0 .. text.len - escapes % 2];
    var p = Parser{ .re = .{ .alloc = alloc, .options = options }, .rest = source };
    errdefer {
        message.* = p.message;
        if (offset) |at| at.* = source.len - p.rest.len;
    }
    errdefer p.re.deinit();
    if (options.libregexp) {
        var parser = LibParser{ .p = &p };
        p.re.start = try parser.compileExpression();
        return p.re;
    }
    if (source.len == 0) {
        p.re.start = try p.emit(.accept);
        return p.re;
    }
    const frag = try p.expression(if (options.grep_continuation) 2 else 0);
    if (p.rest.len != 0) return p.invalid("unmatched right paren");
    p.link(frag.tail, try p.emit(.accept));
    p.re.start = frag.start;
    return p.re;
}

pub const Reprog = Regex;
pub const Resub = ?Span;

pub fn regcomp(a: Allocator, pattern: Str) !Reprog {
    return compile(a, pattern, .{ .libregexp = true });
}
pub fn regcomplit(a: Allocator, pattern: Str) !Reprog {
    return compile(a, pattern, .{ .libregexp = true, .literal = true });
}
pub fn regcompnl(a: Allocator, pattern: Str) !Reprog {
    return compile(a, pattern, .{ .libregexp = true, .dot_newline = true });
}
pub fn regerror(out: *std.Io.Writer, message: Str) !void {
    try out.print("regerror: {s}\n", .{std.mem.sliceTo(message, 0)});
}

/// A non-null first capture limits the search on entry. Its end acts as
/// end of line but its start does not introduce a new beginning of line.
/// All offsets refer to the original string, in bytes or runes respectively.
fn execute(comptime T: type, re: *const Reprog, input: []const T, captures: []Resub) !bool {
    const region = if (captures.len != 0) captures[0] else null;
    @memset(captures, null);
    const start = if (region) |r| r.start else 0;
    const end = if (region) |r| @min(r.end, input.len) else input.len;
    if (start > end) return false;
    const text = input[0 .. start + std.mem.sliceTo(input[start..end], 0).len];
    var work: Workspace(128) = .{};
    defer work.deinit(re.alloc);
    const match = try work.search(re, T, text, start) orelse return false;
    const n = @min(captures.len, match.groups.len);
    @memcpy(captures[0..n], match.groups[0..n]);
    return true;
}

pub fn regexec(re: *const Reprog, input: Str, captures: []Resub) !bool {
    return execute(u8, re, input, captures);
}
pub fn rregexec(re: *const Reprog, input: []const u21, captures: []Resub) !bool {
    return execute(u21, re, input, captures);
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
        if (!re.options.libregexp and class.negated and (c == '\n' or (re.options.grep and c > 0xffff))) return false;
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

    /// The caller may have replaced the prefix before start. Only ^
    /// at the search boundary needs context from the new prefix.
    pub fn findAfter(m: *EditorMatcher, input: Str, start: usize, at_bol: bool) !?Capture(10) {
        return m.work.scan(&m.re, u8, input, start, input.len, false, .normal, at_bol);
    }

    /// sam's text commands search a range of the original document. A
    /// newline is required for $, and a match may start at the limit only
    /// when the search starts there too. Keep the queues across iterations.
    pub fn findSam(m: *EditorMatcher, input: Str, region: Span) !?Capture(10) {
        return m.findText(input, region, .sam);
    }
    pub fn findText(m: *EditorMatcher, input: Str, region: Span, mode: enum { sam, acme_edit }) !?Capture(10) {
        const bounds: Bounds = if (mode == .acme_edit) .edit_text else .sam_text;
        return m.work.bounded(&m.re, u8, input, region.start, @min(region.end, input.len), false, bounds);
    }
    pub const AddressMode = enum { sam, acme, acme_edit };
    pub fn findAddress(m: *EditorMatcher, input: Str, region: Span, reverse: bool, mode: AddressMode) !?Span {
        const bounds: Bounds = switch (mode) {
            .sam => .sam_address,
            .acme => .normal,
            .acme_edit => .edit_address,
        };
        const match = (try m.work.bounded(&m.re, u8, input, region.start, @min(region.end, input.len), reverse, bounds)) orelse return null;
        return match.groups[0];
    }
};

const Bounds = enum { normal, sam_text, edit_text, sam_address, edit_address };
fn Workspace(comptime groups: usize) type {
    return struct {
        const State = Capture(groups);
        const Visit = struct { pos: usize, start: usize };
        const Thread = struct { pc: usize, match: State, skip: u3 = 0 };
        current: std.ArrayList(Thread) = .empty,
        next: std.ArrayList(Thread) = .empty,
        visited: []Visit = &.{},

        fn deinit(work: *@This(), alloc: Allocator) void {
            work.current.deinit(alloc);
            work.next.deinit(alloc);
            alloc.free(work.visited);
        }

        fn search(work: *@This(), re: *const Regex, comptime T: type, input: []const T, start: usize) !?State {
            return work.bounded(re, T, input, start, input.len, false, .normal);
        }
        fn bounded(work: *@This(), re: *const Regex, comptime T: type, input: []const T, start: usize, end: usize, reverse: bool, mode: Bounds) !?State {
            return work.scan(re, T, input, start, end, reverse, mode, null);
        }
        fn scan(work: *@This(), re: *const Regex, comptime T: type, input: []const T, start: usize, end: usize, reverse: bool, mode: Bounds, start_bol: ?bool) !?State {
            const alloc = re.alloc;
            const current = &work.current;
            const next = &work.next;
            current.clearRetainingCapacity();
            next.clearRetainingCapacity();
            if (work.visited.len == 0) work.visited = try alloc.alloc(Visit, re.code.items.len);
            const visited = work.visited;
            @memset(visited, .{ .pos = std.math.maxInt(usize), .start = 0 });
            var best: ?State = null;
            var pos = start;
            while (pos <= end) {
                // libregexp/regexec.c restarts a leading BOL search at
                // the next newline, even if this position is already the
                // start of a line after a failed match on an empty line.
                if (T == u8 and re.options.libregexp_bol_scan and pos != start and current.items.len == 0 and re.code.items[re.start].op == .bol) {
                    pos = (std.mem.findScalarPos(u8, input[0..end], pos, '\n') orelse break) + 1;
                }
                const rune: ?utf.Rune = if (pos == input.len) null else if (T == u8) decode(input[pos..], re.options.grep) else .{ .value = input[pos], .width = 1 };
                const c = if (rune) |r| r.value else 0;
                // In sam's address machine, forward starts are before EOF
                // and reverse starts are after BOF. A reverse search runs
                // the forward machine and compares match ends at acceptance.
                const can_start = switch (mode) {
                    .normal => true,
                    .sam_text, .edit_text => pos < end or start == end,
                    .sam_address, .edit_address => reverse or pos < end,
                };
                if ((reverse or best == null) and can_start) {
                    var initial = State{};
                    initial.groups[0] = .{ .start = pos, .end = pos };
                    try current.append(alloc, .{ .pc = re.start, .match = initial });
                }
                // libregexp and Acme rxexecute append split alternatives
                // to the current list. The first path wins capture ties
                // when both paths produce the same whole match.
                const fifo = re.options.libregexp or mode == .edit_text;
                if (!fifo) std.mem.reverse(Thread, current.items);
                var head: usize = 0;
                while (head < current.items.len) {
                    var t = if (fifo) current.items[head] else current.pop().?;
                    if (fifo) head += 1;
                    if (t.skip != 0) {
                        t.skip -= 1;
                        try next.append(alloc, t);
                        continue;
                    }
                    // A delayed branch can reach the same instruction
                    // with an earlier start. Only that can improve it.
                    const origin = t.match.groups[0].?.start;
                    while (visited[t.pc].pos != pos or origin < visited[t.pc].start) {
                        visited[t.pc] = .{ .pos = pos, .start = origin };
                        const inst = re.code.items[t.pc];
                        t.pc = inst.next;
                        switch (inst.op) {
                            .char, .class, .dot => {
                                if (rune == null) break;
                                t.skip = re.consume(inst.op, input[pos], rune.?) orelse break;
                                try next.append(alloc, t);
                                break;
                            },
                            .bol => {
                                const bol = if (pos == start and start_bol != null) start_bol.? else pos == 0 or input[pos - 1] == '\n';
                                if (!bol) break;
                            },
                            .eol => {
                                // Only sam's backward address machine accepts EOF
                                // as a line end. Acme Edit requires a newline.
                                const eof_ok = mode == .normal or (mode == .sam_address and reverse);
                                if (c != '\n' and !(eof_ok and rune == null)) break;
                            },
                            .jump => {},
                            .split => |other| try current.append(alloc, .{ .pc = other, .match = t.match }),
                            .open => |i| {
                                if (i < groups) t.match.groups[i] = .{ .start = pos, .end = pos };
                            },
                            .close => |i| {
                                if (i < groups) t.match.groups[i].?.end = pos;
                            },
                            .accept => {
                                if ((mode == .sam_address or mode == .edit_address) and reverse and pos == 0) break;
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
                current.clearRetainingCapacity();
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
        return initCompiled(alloc, try compileAt(alloc, pattern, options, &message, offset));
    }

    pub fn initDiagnostic(alloc: Allocator, pattern: Str, options: Options, message: *Str) !Matcher {
        return initCompiled(alloc, try compileDiagnostic(alloc, pattern, options, message));
    }

    fn initCompiled(alloc: Allocator, compiled: Regex) !Matcher {
        var re = compiled;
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
        return try m.search(input, 0, .first, true) != null;
    }

    /// Leftmost longest span, without storing captures on every thread.
    pub fn find(m: *Matcher, input: Str, offset: usize) !?Span {
        return m.search(input, offset, .longest, true);
    }

    /// grep consumes a start-of-file token and one newline per record,
    /// even if the final record was unterminated. Keep states reached by
    /// consuming the newline for the following line in the same file.
    pub fn grepLine(m: *Matcher, input: Str, first_line: bool) !bool {
        std.debug.assert(m.re.options.grep);
        return try m.search(input, 0, .line, first_line) != null;
    }

    fn search(m: *Matcher, input: Str, offset: usize, comptime mode: enum { first, longest, line }, reset: bool) !?Span {
        if (offset > input.len) return null;
        const alloc = m.re.alloc;
        var best: ?Span = null;
        @memset(m.visited, std.math.maxInt(usize));
        if (reset) m.active.clearRetainingCapacity();
        m.next.clearRetainingCapacity();
        var begin = mode == .line and reset;
        var pos = offset;
        while (true) {
            const generation = if (begin) 0 else pos + 1;
            const at_end = !begin and pos == input.len;
            const rune: ?utf.Rune = if (begin) null else if (mode == .line and at_end)
                .{ .value = '\n', .width = 1 }
            else
                decode(input[pos..], m.re.options.grep);
            const c = if (rune) |r| r.value else 0;
            if (mode == .line or best == null) try m.active.append(alloc, .{ .pc = m.re.start, .start = pos });
            // Earlier starts must visit each instruction before later ones.
            if (mode == .longest) std.mem.reverse(State, m.active.items);
            while (m.active.pop()) |start| {
                if (start.skip != 0) {
                    try m.next.append(alloc, .{ .pc = start.pc, .start = start.start, .skip = start.skip - 1 });
                    continue;
                }
                var pc = start.pc;
                while (m.visited[pc] != generation) {
                    m.visited[pc] = generation;
                    const inst = m.re.code.items[pc];
                    switch (inst.op) {
                        .accept => {
                            const span: Span = .{ .start = start.start, .end = pos };
                            if (mode == .first) return span;
                            if (best == null or span.start <= best.?.start) best = span;
                            break;
                        },
                        .open, .close, .jump => {},
                        .split => |other| try m.active.append(alloc, .{ .pc = other, .start = start.start }),
                        .bol => if (mode == .line) {
                            // grep.y treats ^ as a consuming transition.
                            if (begin or at_end) try m.next.append(alloc, .{ .pc = inst.next, .start = start.start });
                            break;
                        } else if (pos != 0 and input[pos - 1] != '\n') break,
                        .eol => if (begin or (rune != null and c != '\n')) break,
                        else => {
                            if (rune == null) break;
                            const skip = m.re.consume(inst.op, if (at_end) '\n' else input[pos], rune.?) orelse break;
                            try m.next.append(alloc, .{ .pc = inst.next, .start = start.start, .skip = skip });
                            break;
                        },
                    }
                    pc = inst.next;
                }
            }
            if (mode != .line and (at_end or (best != null and m.next.items.len == 0))) return best;
            std.mem.swap(std.ArrayList(State), &m.active, &m.next);
            if (at_end) return best;
            if (begin) {
                begin = false;
                continue;
            }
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

test "grep compares supplementary class endpoints byte by byte" {
    const t = std.testing;
    var m = try Matcher.init(t.allocator, "^[\u{10000}-\u{50fff}]+$", .{ .grep = true });
    defer m.deinit();
    try t.expect(try m.matches("\u{10000}\u{50fff}"));
    try t.expect(!try m.matches("\u{20000}"));
    var empty = try Matcher.init(t.allocator, "[\u{30000}-\u{40fff}]", .{ .grep = true });
    defer empty.deinit();
    try t.expect(!try empty.matches("\u{30000}\u{40fff}\xff"));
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

test "libregexp searches respect region end, NUL termination and output capacity" {
    const t = std.testing;
    var re = try regcomp(t.allocator, "(λ+)$\x00ignored");
    defer re.deinit();
    var captures: [3]Resub = .{ .{ .start = 1, .end = 5 }, null, null };
    try t.expect(try regexec(&re, "xλλz", &captures));
    try t.expectEqual(Span{ .start = 1, .end = 5 }, captures[1].?);
    try t.expect(captures[2] == null);
    var dst: [4]u8 = undefined;
    try t.expectEqualStrings("λ\xce", regsub("xλλz", "\\1", &dst, &captures));
    try t.expectEqual(0, dst[3]);
    try t.expectEqualStrings("", regsub("", "&\\9", &dst, &.{}));
    try t.expectEqualStrings("x", regsub("", "x\x00y", &dst, &.{}));
    captures[0] = null;
    try t.expect(!try regexec(&re, "x\x00λ", &captures));
    for (captures) |capture| try t.expect(capture == null);
    try t.expect(try rregexec(&re, &.{ 'λ', 0, 'z' }, &captures));
    try t.expectEqual(Span{ .start = 0, .end = 1 }, captures[1].?);
}

test "libregexp variants and equal-length capture precedence" {
    const t = std.testing;
    var literal = try regcomplit(t.allocator, "a.b");
    defer literal.deinit();
    try t.expect(try regexec(&literal, "a.b", &.{}));
    try t.expect(!try regexec(&literal, "axb", &.{}));
    var nl = try regcompnl(t.allocator, "a.b");
    defer nl.deinit();
    try t.expect(try regexec(&nl, "a\nb", &.{}));
    var re = try regcomp(t.allocator, "(a*)(a*)");
    defer re.deinit();
    var captures: [3]Resub = @splat(null);
    try t.expect(try regexec(&re, "a", &captures));
    try t.expectEqual(Span{ .start = 0, .end = 1 }, captures[1].?);
    try t.expectEqual(Span{ .start = 1, .end = 1 }, captures[2].?);
}

test "libregexp dash replaces prior range end, including the implicit newline" {
    const t = std.testing;
    var re = try regcomp(t.allocator, "[a-b-d]+");
    defer re.deinit();
    var captures: [1]Resub = .{null};
    try t.expect(try regexec(&re, "abcde", &captures));
    try t.expectEqual(Span{ .start = 0, .end = 4 }, captures[0].?);
    var neg = try regcomp(t.allocator, "[^-a]");
    defer neg.deinit();
    try t.expect(!try regexec(&neg, "!A", &.{}));
    try t.expect(try regexec(&neg, "b", &.{}));
    const letters: [32]u8 = @splat('a');
    try t.expectError(error.InvalidPattern, regcomp(t.allocator, "[" ++ &letters ++ "]"));
}

test "libregexp counts implicit operators and the initial stack marker" {
    const t = std.testing;
    const open: [20]u8 = @splat('(');
    const close: [20]u8 = @splat(')');
    const nested = open[1..] ++ "a" ++ close[1..];
    var re = try regcomp(t.allocator, nested);
    defer re.deinit();
    try t.expect(try regexec(&re, "a", &.{}));
    for ([_]Str{
        &open ++ "a" ++ &close,
        open[1..] ++ "a+" ++ close[1..],
        open[1..] ++ "ab" ++ close[1..],
        "a(a(a(a(a(a(a(a(a(a(a))))))))))",
        "a|(a|(a|(a|(a|(a|(a|(a|(a|(a|(a))))))))))",
    }) |expr| {
        var message: Str = undefined;
        try t.expectError(error.InvalidPattern, compileDiagnostic(t.allocator, expr, .{ .libregexp = true }, &message));
        try t.expectEqualStrings("can't happen: operator stack overflow", message);
        // Editor and grep parsers do not inherit libregexp's fixed stacks.
        for ([_]bool{ false, true }) |grep| {
            var custom = try compile(t.allocator, expr, .{ .grep = grep });
            custom.deinit();
        }
    }
}

test "libregexp reports errors in reduction order" {
    const t = std.testing;
    for ([_]Str{ "a|)", "a()", "a|(", "?*", "*[", "x|*" }, [_]Str{
        "unmatched right paren",
        "missing operand for ",
        "unmatched left paren",
        "missing operand for ?",
        "malformed '[]'",
        "missing operand for |",
    }) |expr, expected| {
        var message: Str = undefined;
        try t.expectError(error.InvalidPattern, compileDiagnostic(t.allocator, expr, .{ .libregexp = true }, &message));
        try t.expectEqualStrings(expected, message);
    }
}

test "grep complements preserve empty spans and check UTF range lengths" {
    const t = std.testing;
    try t.expectError(error.GrepClassLength, compile(t.allocator, "[a-🐈]", .{ .grep = true }));
    var m = try Matcher.init(t.allocator, "[^ab]", .{ .grep = true });
    defer m.deinit();
    try t.expect(try m.matches("\xff"));
    try t.expect(!try m.matches("\xfe"));
    try t.expect(!try m.matches("ab"));
    var ordinary = try Matcher.init(t.allocator, "[a-🐈]", .{});
    defer ordinary.deinit();
    try t.expect(try ordinary.matches("日"));
}

test "grep groups do not exhaust libregexp capture slots" {
    var pattern: [450]u8 = undefined;
    for (0..150) |i| @memcpy(pattern[3 * i ..][0..3], "(a)");
    const input: [150]u8 = @splat('a');
    var m = try Matcher.init(std.testing.allocator, &pattern, .{ .grep = true });
    defer m.deinit();
    try std.testing.expectEqual(@as(?Span, .{ .start = 0, .end = 150 }), try m.find(&input, 0));
}
