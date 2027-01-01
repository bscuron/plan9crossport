// Tagged records in movie.c and slang.c. Both printers count bytes, even
// when the field contains a multibyte character.
const std = @import("std");
const Str = []const u8;

fn piece(p: anytype, text: Str, slang_entry: bool) !void {
    var last: u8 = 0;
    for (text) |byte| {
        const c = if (byte == '\n') ' ' else byte;
        if (!(c == ' ' and last == ' ') and !(slang_entry and c == '@')) try p.byte(c);
        last = c;
    }
}

// mget searches after a newline (skipping the $$ record header). A space
// at the start of the next line continues the value of the current tag.
fn movieField(rest: *Str, tag: Str) ?Str {
    var text = rest.*;
    while (std.mem.findScalar(u8, text, '\n')) |e| {
        text = text[e + 1 ..];
        if (text.len < 3 or !std.mem.startsWith(u8, text, tag)) continue;
        const value = text[3..];
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, value, pos, '\n')) |end| {
            if (end + 1 == value.len or value[end + 1] != ' ') {
                rest.* = value[end..];
                return value[0..end];
            }
            pos = end + 1;
        }
        rest.* = "";
        return value[0..value.len -| 1];
    }
    return null;
}

fn first(entry: Str, tag: Str) ?Str {
    var rest = entry;
    return movieField(&rest, tag);
}

fn credits(p: anytype, entry: Str, tag: Str, label: Str) !bool {
    var rest = entry;
    var found = false;
    while (movieField(&rest, tag)) |value| {
        try p.put(if (found) ", " else label);
        found = true;
        if (std.mem.findScalarLast(u8, value, '_')) |split| {
            const role = value[0..split];
            const name = value[split + 1 ..];
            const self = std.mem.startsWith(u8, name, "Himself") or std.mem.startsWith(u8, name, "Herself");
            try piece(p, if (self) role else name, false);
            try p.put(" (");
            try piece(p, if (self) name else role, false);
            try p.byte(')');
        } else try piece(p, value, false);
    }
    return found;
}

pub fn movie(p: anytype, entry: Str, cmd: u8) !void {
    if (cmd == 'r') return p.out.writeAll(entry);
    if (first(entry, "TI")) |title| {
        try piece(p, title, false);
        try p.nl(0);
    }
    if (cmd == 'h') return;
    try p.nl(2);
    var details = false;
    for ([_]Str{ "RD", "CO", "RT", "MP", "BW" }, [_]Str{ "Released: ", "", "Running time: ", "", "" }) |tag, label| {
        const value = first(entry, tag) orelse continue;
        if (details) try p.put(", ");
        details = true;
        try p.put(label);
        if (std.mem.eql(u8, tag, "BW")) {
            try p.put(if (value.len > 0 and std.ascii.toLower(value[0]) == 'c') "Color" else "B&W");
        } else try piece(p, value, false);
    }
    if (details) {
        try p.byte('.');
        try p.nl(1);
    }
    if (first(entry, "VD")) |video| {
        try p.put("Video: ");
        try piece(p, video, false);
        try p.nl(1);
    }
    if (try credits(p, entry, "AU", "By: ")) try p.nl(1);
    for ([_]Str{ "DR", "PR", "CN" }, [_]Str{ "Director: ", "Producer: ", "Cinematograpy: " }) |tag, label| {
        const value = first(entry, tag) orelse continue;
        try p.put(label);
        try piece(p, value, false);
        try p.nl(1);
    }
    _ = try credits(p, entry, "CR", "Other Credits: ");
    try p.nl(2);
    _ = try credits(p, entry, "CA", "Cast: ");
    try p.nl(2);
    if (try credits(p, entry, "AW", "Awards: ")) try p.nl(2);
    for ([_]Str{ "NT", "AB" }) |tag| {
        const value = first(entry, tag) orelse continue;
        try piece(p, value, false);
        try p.nl(2);
    }
    var rest = entry;
    var paragraph = false;
    while (movieField(&rest, "TX")) |value| {
        if (paragraph) try p.nl(1);
        try piece(p, value, false);
        paragraph = true;
    }
    try p.nl(0);
}

const Tag = enum { df, dx, et, ex, la, me, nu, pr, ps, xr, xx };

fn slangPiece(p: anytype, tag: Tag, value: Str, head: bool) !void {
    if (head) {
        if (tag == .me) try piece(p, value, true);
        return;
    }
    switch (tag) {
        .me => try p.nl(0),
        .nu => try p.nl(2),
        .ps => try p.nl(1),
        .pr, .et => try p.byte('['),
        .la => try p.byte('('),
        .ex => try p.put("E.g., "),
        .xr, .xx => try p.put("See "),
        else => {},
    }
    try piece(p, value, true);
    switch (tag) {
        .me => try p.nl(0),
        .ps => try p.put(". "),
        .et, .pr => try p.put("] "),
        .la => try p.put(") "),
        else => try p.put(".  "),
    }
}

pub fn slang(p: anytype, entry: Str, cmd: u8) !void {
    var pos: usize = 0;
    var start: usize = 0;
    var current: ?Tag = null;
    while (pos < entry.len) {
        const end = std.mem.findScalarPos(u8, entry, pos, '\n') orelse entry.len;
        const line = entry[pos..end];
        if (line.len >= 3 and line[2] == ' ') {
            const tag = std.meta.stringToEnum(Tag, line[0..2]);
            if (tag != null) {
                if (current) |old| {
                    // sget includes the newline before the next field.
                    try slangPiece(p, old, entry[start..pos], cmd == 'h');
                    if (cmd == 'h') return p.nl(0);
                }
                current = tag;
                start = pos + 3;
            } else if (p.debug_offset != null) std.debug.print("{s}: tag {s}\n\n", .{ p.program, line[0..2] });
        }
        pos = end + 1;
    }
    if (current) |tag| try slangPiece(p, tag, entry[start..@max(start, entry.len -| 1)], cmd == 'h');
    try p.nl(0);
}
