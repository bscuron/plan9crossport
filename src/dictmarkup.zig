// Shared markup printer for plan9port src/cmd/dict/oed.c and pgw.c.
const std = @import("std");
const dictionary = @import("dictdata.zig");
const data = @import("dictoeddata.zig");
const utf = @import("utf.zig");
const Str = []const u8;
const Table = ?*const [95]u21;

// Bgetc consumes the mismatching byte of each partial marker.
pub fn nextWebster(book: Str, start: usize) usize {
    var pos = start + 1;
    while (pos < book.len) {
        const begin = std.mem.findScalarPos(u8, book, pos, '<') orelse break;
        pos = begin + 1;
        for ("p><hw>", 0..) |expected, i| {
            if (pos == book.len) return pos;
            const c = book[pos];
            pos += 1;
            if (i == 2 and c == '{') return begin;
            if (c != expected) break;
        } else return begin;
    }
    return book.len;
}

pub fn nextOed(book: Str, start: usize) usize {
    var pos = start + 1;
    while (pos < book.len) {
        const begin = pos + (std.mem.findScalar(u8, book[pos..], '<') orelse break);
        pos = begin + 1;
        if (pos < book.len and book[pos] == 'v') pos += 1;
        if (pos >= book.len) break;
        pos += 1;
        if (book[pos - 1] != 'e' or pos == book.len) continue;
        if (book[pos] == '>' or book[pos] == ' ') return begin;
        pos += 1;
    }
    return book.len;
}

fn special(name: Str, table: []const struct { Str, data.Special }) ?data.Special {
    var low: usize = 0;
    var high: usize = table.len;
    while (low < high) {
        const mid = (low + high - 1) / 2;
        const pair = table[mid];
        switch (std.mem.order(u8, name, pair[0])) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return pair[1],
        }
    }
    return null;
}

// gettag reuses four value buffers. A bare attribute reads the previous
// value in its slot, even across entries. Keep slices of the session's book.
pub const OedValues = [4]Str;

const OedTag = struct {
    open: bool = true,
    name: Str = "",
    keys: [5]Str = @splat(""),
    count: usize = 0,

    fn parse(text: *Str, values: *OedValues) OedTag {
        const input = text.*;
        if (input.len == 0) return .{};
        var tag = OedTag{ .open = input[0] != '/' };
        var dest = &tag.name;
        var start: usize = @intFromBool(!tag.open);
        var pos: usize = 1;
        // The first byte is separate. Each space or '=' resets the
        // 999-byte field limit. A delimiter at EOF is still consumed.
        var limit: usize = 1000;
        while (pos < input.len and pos < limit) {
            const c = input[pos];
            if (c == '>' or pos + 1 == input.len) {
                dest.* = std.mem.sliceTo(input[start..pos], 0);
                text.* = input[pos + 1 ..];
                return tag;
            }
            if (c == ' ' or (c == '=' and tag.count != 0)) {
                dest.* = std.mem.sliceTo(input[start..pos], 0);
                if (c == ' ') {
                    // Extra names go into the scratch slot, while their
                    // values still overwrite the fourth attribute.
                    dest = &tag.keys[tag.count];
                    if (tag.count < values.len) tag.count += 1;
                } else dest = &values[tag.count - 1];
                start = pos + 1;
                limit = start + 999;
            }
            pos += 1;
        }
        dest.* = std.mem.sliceTo(input[start..pos], 0);
        text.* = input[pos..];
        return tag;
    }
};

// Collins gettag and both getspec functions check for EOF before storing
// each byte. Webster's tag reader also reads an initial byte separately.
pub fn takeName(text: *Str, end: u8) Str {
    const first: usize = @intFromBool(end == '>' and text.len != 0);
    const limit = first + 999;
    const prefix = text.*[0..@min(text.len, limit)];
    const n = std.mem.findScalarPos(u8, prefix, first, end) orelse prefix.len;
    const truncated = n == text.len and n > first;
    text.* = text.*[n + @as(usize, @intFromBool(n != prefix.len)) ..];
    return std.mem.sliceTo(prefix[0 .. n - @intFromBool(truncated)], 0);
}

pub fn report(program: Str, offset: ?usize, size: usize, kind: Str, value: Str) void {
    const off = offset orelse return;
    // utils.c formats into a 1000-byte buffer including the final NUL.
    var buf: [999]u8 = undefined;
    var message = std.Io.Writer.fixed(&buf);
    message.print("{s} {d} {d} {f}", .{ kind, off, size, utf.fmtString(value) }) catch {};
    std.debug.print("{s}: {f}\n", .{ program, utf.fmtString(message.buffered()) });
}

const State = struct {
    program: Str,
    webster: bool,
    hidden: bool,
    pending: ?u21 = null,
    table: Table = null,
    stack: [20]Table = undefined,
    depth: usize = 0,
    offset: ?usize,
    size: usize,

    fn diagnostic(s: *State, kind: Str, value: Str) void {
        report(s.program, s.offset, s.size, kind, value);
    }

    fn flush(s: *State, p: anytype) !void {
        if (!s.hidden) if (s.pending) |r| try p.rune(r);
        s.pending = null;
    }

    fn entity(s: *State, p: anytype, name: Str) !void {
        const value = special(name, if (s.webster) &dictionary.entities else &data.specials) orelse blk: {
            s.diagnostic("spec", name);
            break :blk data.Special{ .single = 0xfffd };
        };
        if (value == .accent) {
            if (s.pending) |r| if (value.accent.compose(r)) |combined| {
                s.pending = combined;
                return;
            };
        }
        try s.flush(p);
        switch (value) {
            .single => |r| s.pending = r,
            .multiple => |text| if (!s.hidden) try p.put(text),
            .paragraph => if (!s.hidden) try p.nl(1),
            .accent => {},
        }
    }

    fn translate(s: *State, table: Table, open: bool) void {
        if (open) {
            if (s.depth == s.stack.len) {
                if (s.offset != null) std.debug.print("{s}: translation stack overflow\n", .{s.program});
                return;
            }
            s.stack[s.depth] = s.table;
            s.depth += 1;
            s.table = table;
        } else if (s.depth != 0) {
            s.depth -= 1;
            s.table = s.stack[s.depth];
        } else if (s.offset != null) std.debug.print("{s}: translation stack underflow\n", .{s.program});
    }

    fn status(s: *State, p: anytype, name: Str) !void {
        const r: u21 = switch (std.meta.stringToEnum(enum { obs, ali, err, spu, xref }, name) orelse {
            s.diagnostic("status", name);
            return;
        }) {
            .obs => '†',
            .ali => '‖',
            .err, .spu => '¶',
            .xref => return,
        };
        if (!s.hidden) try p.rune(r);
    }

    fn websterTag(s: *State, p: anytype, text: Str, head: bool) !void {
        const open = text.len == 0 or text[0] != '/';
        const name = if (open) text else text[1..];
        // Uppercase BR follows b and blockquote in pgw.c. Its binary
        // search therefore fails for both of those lowercase names.
        const Tag = enum { BR, cd, col, def, hw, i, p, pos, sn, u, wf };
        const t = std.meta.stringToEnum(Tag, name) orelse {
            s.diagnostic("tag", name);
            return;
        };
        if (head and t == .hw) {
            if (!open and !s.hidden) try p.byte(' ');
            s.hidden = !open;
        }
        if (s.hidden) return;
        switch (t) {
            .sn => if (open) try p.nl(2),
            .p => try p.nl(@intFromBool(open)),
            .col, .BR => if (open) try p.nl(1),
            .u => try p.byte('/'),
            else => {},
        }
    }

    fn tag(s: *State, p: anytype, text: *Str, values: *OedValues, head: bool) !void {
        const parsed = OedTag.parse(text, values);
        const open = parsed.open;
        const t = std.meta.stringToEnum(data.Tag, parsed.name) orelse {
            s.diagnostic("tag", parsed.name);
            return;
        };
        var number: ?Str = null;
        var st: ?Str = null;
        for (parsed.keys[0..parsed.count], 0..) |key, i| {
            if (std.mem.eql(u8, key, "num")) number = values[i] else if (std.mem.eql(u8, key, "st")) st = values[i] else if (!std.mem.eql(u8, key, "cols")) s.diagnostic("aux", key);
        }
        switch (t) {
            .e, .ve => {
                if (!s.hidden) try p.nl(0);
                if (open) if (st) |v| try s.status(p, v);
            },
            .ed, .et, .etym => if (!s.hidden) try p.byte(if (open) '[' else ']'),
            .pr => if (!s.hidden) try p.byte(if (open) '(' else ')'),
            .in => s.translate(&data.sub, open),
            .hm, .su, .fq => s.translate(&data.sup, open),
            .gk => s.translate(&data.gr, open),
            .ph => s.translate(&data.ph, open),
            .hw => if (head) {
                if (!open and !s.hidden) try p.byte(' ');
                s.hidden = !open;
            },
            .s0, .s1, .s2, .s3, .s4, .s5, .s6, .s7a, .s7n, .sn, .sgk => if (open) {
                if (!s.hidden) try p.nl(2);
                if (st) |v| try s.status(p, v);
                if (s.hidden) return;
                const n = number orelse return;
                switch (t) {
                    .s3, .s5 => {
                        const count = @import("strtol.zig").atoi(n);
                        if (count > 0) for (0..@as(usize, @intCast(count))) |_| try p.byte('*');
                        try p.put("  ");
                    },
                    .s7a, .s7n, .sn => {
                        try p.byte('(');
                        for (n) |b| try p.byte(b);
                        try p.put(") ");
                    },
                    else => {
                        if (t == .sgk) {
                            if (n.len != 0 and std.ascii.isPrint(n[0])) try p.rune(data.gr[n[0] - 32]);
                        } else for (n) |b| try p.byte(b);
                        try p.put(".  ");
                    },
                }
            },
            .cb, .db, .qp, .p => if (open and !s.hidden) try p.nl(1),
            .table => if (!open and !s.hidden) try p.nl(0),
            .col => if (open and !s.hidden) try p.nl(0),
            .dn => if (open and !s.hidden) try p.byte('/'),
            else => {},
        }
    }
};

pub fn print(p: anytype, entry: Str, cmd: u8, webster: bool) !void {
    if (cmd == 'r') {
        for (entry) |b| try p.byte(b);
        return;
    }
    const head = cmd == 'h';
    var s = State{ .program = p.program, .webster = webster, .hidden = head, .offset = p.debug_offset, .size = entry.len };
    var text = entry;
    while (text.len != 0) {
        const raw = text[0] & 0x7f;
        const b = if (webster and raw == '\n') @as(u8, ' ') else raw;
        text = text[1..];
        if (!std.ascii.isPrint(b) or b == '>') continue;
        const r: u21 = if (s.table) |tab| tab[b - 32] else b;
        if (r == '&') {
            try s.entity(p, takeName(&text, if (webster) ';' else '.'));
        } else {
            try s.flush(p);
            if (r != '<') {
                s.pending = r;
            } else if (webster) {
                try s.websterTag(p, takeName(&text, '>'), head);
            } else try s.tag(p, &text, &p.state.oed_values, head);
        }
    }
    // The C printer relies on the closing tag to flush the last character.
    if (head) try p.nl(0);
}

test "OED attribute slots retain values and stop at field limits" {
    var values: OedValues = @splat("");
    var text: Str = "s1 num=3=4 st=obs cols=2 num=X ignored=Z>tail";
    const tag = OedTag.parse(&text, &values);
    try std.testing.expectEqualStrings("s1", tag.name);
    try std.testing.expectEqual(4, tag.count);
    try std.testing.expectEqualStrings("num", tag.keys[3]);
    try std.testing.expectEqualStrings("4", values[0]);
    try std.testing.expectEqualStrings("Z", values[3]);
    try std.testing.expectEqualStrings("tail", text);

    text = "sn num st>next";
    _ = OedTag.parse(&text, &values);
    try std.testing.expectEqualStrings("4", values[0]);
    try std.testing.expectEqualStrings("obs", values[1]);

    const padding: [999]u8 = @splat('a');
    text = "sn num=" ++ padding ++ "b>tail";
    _ = OedTag.parse(&text, &values);
    try std.testing.expectEqualStrings(&padding, values[0]);
    try std.testing.expectEqualStrings("b>tail", text);
}
