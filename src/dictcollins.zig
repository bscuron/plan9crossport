// Paperback Collins formats from plan9port src/cmd/dict/pcollins{,g}.c.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;
const none: u21 = 0xe800;

pub fn germanEnd(book: Str, start: usize) ?usize {
    if (start >= book.len) return null;
    const rest = book[start + 1 ..];
    if (std.mem.find(u8, rest, "\x05h\x06")) |i| return start + 1 + i;
    const last = std.mem.findScalarLast(u8, rest, '\r') orelse return null;
    return start + 2 + last;
}

// Pairs from dict/utils.c ligtab, indexed by the German overstrike.
fn accent(mark: u21, base: u21) ?u21 {
    var pairs: Str = switch (mark) {
        '/' => "AÁaáCĆcćEÉeégģIÍiíıíLĹlĺNŃnńOÓoóRŔrŕSŚsśUÚuúYÝyýZŹzź",
        '\\' => "AÀaàEÈeèIÌiìıìOÒoòUÙuù",
        ':' => "AÄaäEËeëIÏiïOÖoöUÜuüYŸyÿ",
        ',' => "CÇcçGĢKĶkķLĻlļNŅnņRŖrŗSŞsşTŢtţ",
        '~' => "AÃaãIĨiĩıĩNÑnñOÕoõUŨuũ",
        '^' => "AÂaâCĈcĉEÊeêGĜgĝHĤhĥIÎiîıîJĴjĵOÔoôSŜsŝUÛuûWŴwŵYŶyŷ",
        else => return null,
    };
    while (utf.decode(pairs)) |key| {
        pairs = pairs[key.width..];
        const composed = utf.decode(pairs).?;
        if (key.value == base) return composed.value;
        pairs = pairs[composed.width..];
    }
    return null;
}

const State = struct {
    prev: u21 = none,
    hidden: bool,

    fn flush(s: *State, p: anytype) !void {
        if (!s.hidden and s.prev != none) try p.rune(s.prev);
        s.prev = none;
    }
    fn push(s: *State, p: anytype, r: u21) !void {
        try s.flush(p);
        s.prev = r;
    }
};

fn tag(text: *Str, delim: u8, max: usize) Str {
    const prefix = text.*[0..@min(max, text.len)];
    if (std.mem.findScalar(u8, prefix, delim)) |n| {
        text.* = text.*[n + 1 ..];
        return std.mem.sliceTo(prefix[0..n], 0);
    }
    text.* = text.*[prefix.len..];
    return std.mem.sliceTo(prefix, 0);
}

const accents = std.StaticStringMap(u8).initComptime(.{
    .{ "AC", '/' }, .{ "ac", '/' }, .{ "GR", '\\' }, .{ "gr", '\\' },
    .{ "UM", ':' }, .{ "um", ':' }, .{ "CE", ',' },  .{ "ce", ',' },
    .{ "TI", '~' }, .{ "ti", '~' }, .{ "CI", '^' },  .{ "ci", '^' },
});
const literals = std.StaticStringMap(u21).initComptime(.{
    .{ "AA", 'Å' },
    .{ "Di", 'ı' },
    .{ "EL", '-' },
    .{ "OE", 'Œ' },
    .{ "oe", 'œ' },
    .{ "supe", 'e' },
    .{ "supo", 'o' },
    .{ "~", '~' },
});
const commands = std.StaticStringMap(enum { head, end, hide, restore, double, font }).initComptime(.{
    .{ "H", .head },    .{ "X", .end },     .{ "[", .hide }, .{ "{", .hide },
    .{ "]", .restore }, .{ "~~", .double }, .{ "B", .font }, .{ "I", .font },
    .{ "R", .font },
});

fn paperback(p: anytype, entry: Str, head: bool) !void {
    var state = State{ .hidden = head };
    var saved = false;
    var text = entry;
    while (text.len != 0) {
        const b = text[0] & 0x7f;
        text = text[1..];
        if (b != '>') {
            if (b == '\n') try state.push(p, ' ') else if (b != '<' and std.ascii.isPrint(b)) try state.push(p, b);
            continue;
        }
        const name = tag(&text, '<', 999);
        if (accents.get(name)) |mark| {
            if (accent(mark, state.prev)) |r| state.prev = r else try state.flush(p);
        } else if (literals.get(name)) |r| {
            try state.push(p, r);
        } else if (commands.get(name)) |command| {
            try state.flush(p);
            switch (command) {
                .head => if (head) {
                    state.hidden = false;
                } else if (!state.hidden) try p.nl(0),
                .end => if (head) {
                    state.hidden = true;
                } else if (!state.hidden) try p.put(".  "),
                .hide => {
                    saved = state.hidden;
                    state.hidden = true;
                },
                .restore => state.hidden = saved,
                .double => if (!state.hidden) try p.put("~~"),
                .font => {},
            }
        } else if (!state.hidden) {
            if (p.debug_offset) |offset| std.debug.print("dict: tag {d} {d} {f}\n", .{ offset, entry.len, utf.fmtString(name) });
        }
    }
    // pcollprintentry leaves the final pending rune (usually a line
    // terminator translated to a space) unprinted.
    if (head or !state.hidden) try p.nl(0);
}

fn germanChar(b: u8) u21 {
    return switch (b) {
        0x20...0x7e => b,
        0x0d, 0x12, 0x13, 0x18, 0x1c, 0x8a, 0xf0, 0xf1 => ' ',
        0x11, 0x1f => '-',
        0x90 => 'ß',
        0x91 => 'æ',
        0x93 => 0xe837, // MOE is emitted literally by pcollgprintentry.
        0x97 => 'ø',
        0xa2 => '"',
        0xa3 => '£',
        0xb7 => '~',
        0xb9 => 'i',
        else => none,
    };
}

fn special(name: Str) ?u21 {
    return switch (@import("strtol.zig").atol(name)) {
        1 => '+',
        4 => '=',
        7 => '°',
        11 => '≈',
        69 => '♦',
        114 => '®',
        340 => 'ɛ',
        341 => 'ɔ',
        342 => 'ʌ',
        343 => 'ə',
        345 => 'ʒ',
        346 => 'ʃ',
        347 => 'ɵ',
        348 => 'ʊ',
        349 => 'ˈ',
        351 => 'ɪ',
        352 => 'ɜ',
        354 => 'ɑ',
        355 => '~',
        356 => 'ɒ',
        384 => 'ɳ',
        445 => 'ð',
        else => null,
    };
}

fn german(p: anytype, entry: Str, head: bool) !void {
    var state = State{ .hidden = head };
    var over = false;
    var text = entry;
    while (text.len != 0) {
        const b = text[0];
        text = text[1..];
        const r = switch (b) {
            5 => {
                try state.flush(p);
                const font = tag(&text, 6, 31);
                if (head) state.hidden = !std.mem.startsWith(u8, font, "h");
                continue;
            },
            6 => continue,
            0xba => blk: {
                const name = tag(&text, 0xba, 31);
                if (special(name)) |r| break :blk r;
                try state.flush(p);
                if (!state.hidden) {
                    try p.put("\\N'");
                    for (name) |c| try p.byte(c);
                    try p.byte('\'');
                }
                continue;
            },
            else => germanChar(b),
        };
        if (over) {
            if (!state.hidden) {
                if (accent(r, state.prev)) |v| {
                    try p.rune(v);
                } else {
                    try p.rune(state.prev);
                    if (r == ':') try p.rune('¨') else {
                        try p.byte('^');
                        try p.rune(r);
                    }
                }
            }
            over = false;
            state.prev = none;
        } else if (r == '^') over = true else try state.push(p, r);
    }
    try state.flush(p);
    try p.nl(0);
}

pub fn print(p: anytype, entry: Str, cmd: u8, is_german: bool) !void {
    if (cmd == 'r') {
        for (entry) |b| try p.byte(b);
        try p.nl(0);
    } else if (is_german) try german(p, entry, cmd == 'h') else try paperback(p, entry, cmd == 'h');
}
