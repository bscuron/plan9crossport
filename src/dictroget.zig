// Project Gutenberg Roget's Thesaurus, following dict/roget.c.
const std = @import("std");
const Str = []const u8;
const whitespace = " \t\r\n\x0b\x0c";
const digits = "0123456789";
const separator = " -- ";

pub fn next(book: Str, start: usize) usize {
    // Brdline skips the partial line at start+1, and only advances
    // Boffset for completed lines, even at an unterminated final entry.
    var pos = start +| 1;
    if (pos >= book.len) return pos;
    const first = std.mem.findScalarPos(u8, book, pos, '\n') orelse return pos;
    pos = first + 1;
    while (std.mem.findScalarPos(u8, book, pos, '\n')) |end| {
        const line = book[pos..end];
        if (line.len > 0 and std.ascii.isDigit(line[0]) and std.mem.find(u8, line, separator) != null) break;
        pos = end + 1;
    }
    return pos;
}

fn head(p: anytype, entry: Str) !void {
    var text = entry;
    // rogetprintentry joins words directly, including across annotations
    // followed by more text in the same token. It emits no final newline.
    while (text.len != 0 and !std.mem.startsWith(u8, text, separator)) {
        text = std.mem.trimStart(u8, text, whitespace);
        if (text.len == 0) break;
        if (text[0] == '[' or text[0] == '{') {
            const end = std.mem.findScalar(u8, text, if (text[0] == '[') @as(u8, ']') else '}') orelse break;
            text = text[end + 1 ..];
            continue;
        }
        const n = std.mem.findAny(u8, text, whitespace) orelse text.len;
        if (!std.ascii.isDigit(text[0]) and !std.ascii.isPunctuation(text[0])) {
            for (text[0..n]) |byte| try p.byte(byte);
        }
        text = text[n..];
    }
}

pub fn print(p: anytype, entry: Str, cmd: u8) !void {
    const first = std.mem.findAny(u8, entry, whitespace) orelse entry.len;
    if (cmd == 'h') return head(p, entry[first..]);
    var text = std.mem.trimStart(u8, entry[first..], whitespace);
    var space = false;
    while (text.len != 0) {
        if (text.len > 4 and std.mem.startsWith(u8, text, separator)) {
            try p.nl(2);
            text = text[4..];
            space = false;
        }
        if (text.len > 4 and std.mem.startsWith(u8, text, "&c (")) {
            if (space) try p.byte(' ');
            try p.byte('/');
            text = text[4..];
            const end = std.mem.findScalar(u8, text, ')') orelse text.len;
            for (text[0..end]) |byte| try p.byte(byte);
            text = std.mem.trimStart(u8, text[@min(end + 1, text.len)..], whitespace);
            text = std.mem.trimStart(u8, text, digits);
            try p.byte('/');
            continue;
        }
        if (text.len > 3 and std.mem.startsWith(u8, text, "&c ")) {
            const n = std.mem.findAny(u8, text, digits) orelse break;
            text = std.mem.trimStart(u8, text[n..], digits);
            continue;
        }
        if (text[0] == '\n' and text.len > 1) {
            text = text[1..];
            space = std.ascii.isWhitespace(text[0]);
            if (space) {
                text = std.mem.trimStart(u8, text, whitespace);
                continue;
            }
            try p.nl(2);
        }
        const c = text[0];
        text = text[1..];
        if (std.ascii.isWhitespace(c)) {
            space = true;
        } else {
            // Pending whitespace survives punctuation and is emitted
            // before the next non-punctuation word.
            if (space and c != ';' and c != ',' and c != '.') {
                try p.byte(' ');
                space = false;
            }
            try p.byte(c);
        }
    }
    try p.nl(0);
}
