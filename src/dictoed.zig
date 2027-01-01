// Oxford English Dictionary, second edition. See plan9port src/cmd/dict/oed.c.
const std = @import("std");
const data = @import("dictoeddata.zig");
const utf = @import("utf.zig");
const Str = []const u8;
const Table = ?*const [95]u21;

pub fn next(book: Str, start: usize) usize {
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

fn special(name: Str) ?data.Special {
    var low: usize = 0;
    var high: usize = data.specials.len;
    while (low < high) {
        const mid = (low + high - 1) / 2;
        const pair = data.specials[mid];
        switch (std.mem.order(u8, name, pair[0])) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return pair[1],
        }
    }
    return null;
}

fn take(text: *Str, end: u8, limit: usize) Str {
    const prefix = text.*[0..@min(text.len, limit)];
    const n = std.mem.findScalar(u8, prefix, end) orelse prefix.len;
    text.* = text.*[n + @as(usize, @intFromBool(n != prefix.len)) ..];
    return std.mem.sliceTo(prefix[0..n], 0);
}

const State = struct {
    hidden: bool,
    pending: ?u21 = null,
    table: Table = null,
    stack: [20]Table = undefined,
    depth: usize = 0,
    offset: ?usize,
    size: usize,

    fn diagnostic(s: *State, kind: Str, value: Str) void {
        if (s.offset) |off| std.debug.print("dict: {s} {d} {d} {f}\n", .{ kind, off, s.size, utf.fmtString(value) });
    }

    fn flush(s: *State, p: anytype) !void {
        if (!s.hidden) if (s.pending) |r| try p.rune(r);
        s.pending = null;
    }

    fn entity(s: *State, p: anytype, name: Str) !void {
        const value = special(name) orelse blk: {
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
                if (s.offset != null) std.debug.print("dict: translation stack overflow\n", .{});
                return;
            }
            s.stack[s.depth] = s.table;
            s.depth += 1;
            s.table = table;
        } else if (s.depth != 0) {
            s.depth -= 1;
            s.table = s.stack[s.depth];
        } else if (s.offset != null) std.debug.print("dict: translation stack underflow\n", .{});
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

    fn tag(s: *State, p: anytype, text: Str, head: bool) !void {
        const open = text.len == 0 or text[0] != '/';
        var parts = std.mem.splitScalar(u8, if (open) text else text[1..], ' ');
        const name = parts.first();
        const t = std.meta.stringToEnum(data.Tag, name) orelse {
            s.diagnostic("tag", name);
            return;
        };
        var number: ?Str = null;
        var st: ?Str = null;
        for (0..4) |_| {
            const attr = parts.next() orelse break;
            const key = std.mem.sliceTo(attr, '=');
            const val = attr[@min(key.len + 1, attr.len)..];
            if (std.mem.eql(u8, key, "num")) number = val else if (std.mem.eql(u8, key, "st")) st = val else if (!std.mem.eql(u8, key, "cols")) s.diagnostic("aux", key);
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
                        try p.put(n);
                        try p.put(") ");
                    },
                    else => {
                        if (t == .sgk) {
                            if (n.len != 0 and std.ascii.isPrint(n[0])) try p.rune(data.gr[n[0] - 32]);
                        } else try p.put(n);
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

pub fn print(p: anytype, entry: Str, cmd: u8) !void {
    if (cmd == 'r') {
        for (entry) |b| try p.byte(b);
        return;
    }
    const head = cmd == 'h';
    var s = State{ .hidden = head, .offset = p.debug_offset, .size = entry.len };
    var text = entry;
    while (text.len != 0) {
        const b = text[0] & 0x7f;
        text = text[1..];
        if (!std.ascii.isPrint(b) or b == '>') continue;
        const r: u21 = if (s.table) |tab| tab[b - 32] else b;
        if (r == '&') {
            try s.entity(p, take(&text, '.', 999));
        } else {
            try s.flush(p);
            if (r == '<') try s.tag(p, take(&text, '>', 9000), head) else s.pending = r;
        }
    }
    // The C printer relies on the closing tag to flush the last character.
    if (head) try p.nl(0);
}
