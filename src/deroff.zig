const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn any(s: Str, list: []const Str) bool {
    for (list) |item| if (eq(s, item)) return true;
    return false;
}
fn punct(c: u8) bool {
    return std.mem.findScalar(u8, ".,;?:", c) != null;
}
fn extended(s: Str) bool {
    if (s[0] < 128) return false;
    const c = utf.decode(s).?.value;
    return c != 0x2013 and c != 0x2014;
}

fn words(w: *Io.Writer, s: Str, underscore: bool) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (!std.ascii.isAlphanumeric(s[i]) and !extended(s[i..])) {
            i += utf.decode(s[i..]).?.width;
            continue;
        }
        const start = i;
        var letters: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (std.ascii.isAlphabetic(c) or (underscore and c == '_')) letters += 1 else if (!std.ascii.isDigit(c) and !extended(s[i..]) and !punct(c) and c != '\'' and c != '&' and c != 8) break;
            i += utf.decode(s[i..]).?.width;
        }
        if (letters > 1) try w.print("{s}\n", .{std.mem.trimEnd(u8, s[start..i], "'&.,;?:")});
    }
}

const Deroff = struct {
    io: Io,
    a: Allocator,
    out: *Io.Writer,
    mode: u8 = 0,
    word: bool = false,
    underscore: bool = false,
    ignore: bool = false,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    stop: bool = false,
    failed: bool = false,
    partial: ?[]const u8 = null,
    macro: bool = false,
    table: bool = false,
    left: u8 = 0,
    right: u8 = 0,

    fn macroText(d: *Deroff, s: Str, min: usize) !void {
        var rest = s;
        var found = false;
        var last: u8 = 0;
        while (rest.len > 0) {
            const item = std.mem.trimStart(u8, rest, " \t");
            try d.out.writeAll(rest[0 .. rest.len - item.len]);
            if (item.len == 0) {
                last = 0;
                break;
            }
            const n = std.mem.findAny(u8, item, " \t") orelse item.len;
            const token = item[@intFromBool(item[0] == '"')..n];
            // A separate final punctuation argument is emitted but does
            // not replace the last argument used by the ms punctuation rule.
            if (found and item.len == 1 and punct(item[0])) {
                try d.out.writeByte(item[0]);
                break;
            }
            last = item[n - 1];
            if (token.len > min and std.ascii.isAlphabetic(token[0]) and std.ascii.isAlphabetic(token[1])) {
                for (token) |c| if (c != '"') try d.out.writeByte(c);
                found = true;
            }
            rest = item[n..];
        }
        try d.out.writeByte('\n');
        if (d.mode != 0 and punct(last)) try d.out.print(" {c}\n", .{last});
    }

    fn clean(d: *Deroff, s: Str, macro: bool, buf: *Io.Writer) !void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            i += 1;
            if (c == d.left and c != 0) {
                var quoted = false;
                while (i < s.len) {
                    const ch = s[i];
                    i += 1;
                    if (ch == '\\' and i < s.len) i += 1 else if (ch == '"') quoted = !quoted else if (ch == d.right and !quoted) break;
                }
                try buf.writeAll(if (d.mode != 0) " x" else " ");
            } else if (c == '\\' and i < s.len) {
                if ((macro or d.macro) and s[i] == '\\' and i + 1 < s.len) i += 1;
                const op = s[i];
                i += 1;
                switch (op) {
                    '"' => break,
                    '%' => continue,
                    's' => {
                        if (i < s.len) i += 1;
                        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                        continue;
                    },
                    'f', 'n', '*', '(' => {
                        if (op == '(' or (i < s.len and s[i] == '(')) {
                            if (op != '(') i += 1;
                            const name = s[i..@min(i + 2, s.len)];
                            i += name.len;
                            if (d.mode != 0 and eq(name, "em")) {
                                try buf.writeByte('-');
                                continue;
                            }
                        } else if (i < s.len) i += 1;
                    },
                    '$' => if (i < s.len) {
                        i += 1;
                    },
                    'b', 'x', 'v', 'h', 'w', 'o', 'l', 'L' => if (i < s.len) {
                        const delim = s[i];
                        i += 1;
                        while (i < s.len and s[i] != delim) i += 1;
                        if (i < s.len) i += 1;
                    },
                    else => {},
                }
                try buf.writeByte(' ');
            } else if (d.table and c == 'T' and i < s.len and (s[i] == '{' or s[i] == '}')) {
                i += 1;
                try buf.writeByte(' ');
            } else try buf.writeByte(c);
        }
    }

    fn emit(d: *Deroff, line: Str, macro: bool, min: usize) !void {
        var buf = Io.Writer.Allocating.init(d.a);
        defer buf.deinit();
        try d.clean(line, macro, &buf.writer);
        const text = buf.written();
        if (text.len == 0) return;
        if (d.word) return words(d.out, text, d.underscore);
        if (macro) return d.macroText(text, min);
        try d.out.print("{s}\n", .{text});
    }

    fn pic(d: *Deroff, line: Str) !void {
        var buf = Io.Writer.Allocating.init(d.a);
        defer buf.deinit();
        var inside = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            if (line[i] == '"') {
                inside = !inside;
                if (!inside) try buf.writer.writeByte(' ');
            } else if (inside) {
                if (line[i] == '\\' and i + 1 < line.len) i += 1;
                try buf.writer.writeByte(line[i]);
            }
        }
        if (buf.written().len == 0) return;
        if (d.word) return words(d.out, buf.written(), d.underscore);
        try d.out.print("{s}\n\n", .{buf.written()});
    }

    fn process(d: *Deroff, text: Str, depth: usize) anyerror!void {
        if (depth > 64) return error.TooManyIncludes;
        var input = std.mem.splitScalar(u8, text, '\n');
        var block: Str = "";
        var list_depth: usize = 0;
        var centered: usize = 0;
        var skip = false;
        var eqn_punct: u8 = 0;
        var eqn_text = false;
        var display_equation = false;
        const ms = d.mode != 0;
        while (input.next()) |raw| {
            if (d.stop) return;
            // Input files and included fragments share one character stream.
            // The final partial line is never emitted without a newline.
            if (input.index == null and raw.len == 0) break;
            const joined = if (d.partial) |prefix| blk: {
                const full = try std.mem.concat(d.a, u8, &.{ prefix, raw });
                d.a.free(prefix);
                d.partial = null;
                break :blk full;
            } else null;
            defer if (joined) |bytes| d.a.free(bytes);
            const line = joined orelse raw;
            if (input.index == null) {
                d.partial = try d.a.dupe(u8, line);
                break;
            }
            const command = line.len > 0 and (line[0] == '.' or line[0] == '\'');
            const request = if (command) std.mem.trimStart(u8, line[1..], " \t") else "";
            const name = request[0..@min(2, request.len)];
            const rest = request[name.len..];
            if (centered != 0) {
                if (!std.mem.startsWith(u8, line, ".")) {
                    centered -= 1;
                } else if ((eq(name, "ce") and std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " "), "0")) or
                    (name.len > 0 and name[0] == 'P') or (name.len > 1 and name[1] == 'P')) centered = 0;
                continue;
            }
            if (block.len != 0) {
                if (eq(block, "]")) {
                    if (std.mem.startsWith(u8, line, ".]")) {
                        if (punct(line[line.len - 1])) try d.out.print(" {c}", .{line[line.len - 1]});
                        block = "";
                    }
                    continue;
                }
                if (eq(block, "DE") and eq(name, "EQ")) {
                    block = "EN";
                    display_equation = true;
                    eqn_punct = 0;
                    eqn_text = true;
                    continue;
                }
                if (eq(block, "LE")) {
                    if (name.len == 2 and name[1] == 'L') list_depth += 1;
                    if (eq(name, "LE") and list_depth > 0) {
                        list_depth -= 1;
                        continue;
                    }
                }
                if (eq(block, "fi") and (any(name, &.{ "P", "H" }) or
                    (d.mode == 's' and name.len == 2 and name[1] == 'P') or
                    (d.mode != 's' and eq(name, "HU"))))
                {
                    block = "";
                    continue;
                }
                if (eq(block, "table")) {
                    if (std.mem.findScalar(u8, line, '.') != null) {
                        d.table = true;
                        block = "";
                    }
                } else if (eq(block, name)) {
                    if (eq(block, "EN") and ms and eqn_text) {
                        try d.out.writeAll("x ");
                        if (eqn_punct != 0) try d.out.print("{c}\n", .{eqn_punct});
                    } else if (ms and any(block, &.{ "DE", "NE", "KE", "PE", "fi", "LE" })) try d.out.writeAll(if (display_equation) "\n" else " .\n");
                    block = if (display_equation and eq(block, "EN")) "DE" else "";
                    if (block.len == 0) display_equation = false;
                } else if (eq(block, "EN")) {
                    if (std.mem.startsWith(u8, line, "delim")) {
                        const pair = std.mem.trimStart(u8, line[5..], " ");
                        if (pair.len >= 2 and !eq(pair, "off")) {
                            d.left = pair[0];
                            d.right = pair[1];
                        } else d.left = 0;
                        eqn_text = false;
                    } else {
                        const trimmed = std.mem.trimEnd(u8, line, " ");
                        if (trimmed.len > 0) {
                            const c = trimmed[trimmed.len - 1];
                            eqn_punct = if (punct(c)) c else 0;
                        }
                    }
                } else if (eq(block, "PE") and !ms) try d.pic(line);
                continue;
            }
            if (skip) {
                if (name.len == 0 or name[0] > 'Z') continue;
                skip = false;
            }
            if (!command) {
                try d.emit(line, false, 0);
                continue;
            }
            if (ms and std.mem.startsWith(u8, name, "[")) {
                block = "]";
                continue;
            }
            if (eq(name, "..")) {
                if (ms) continue;
                const suffix = std.mem.trimStart(u8, rest, ".");
                if (d.word and suffix.len == 0) {
                    try d.emit(input.next() orelse break, true, 2);
                } else if (suffix.len != 0) try d.emit(suffix[@intFromBool(d.word)..], true, 2);
                continue;
            }
            if (eq(name, ".")) d.macro = false;
            if (name.len < 2 or any(name, &.{ "\\\"", "tm", "hw" })) continue;
            if (any(name, &.{ "so", "nx" })) {
                if (d.ignore) continue;
                var it = std.mem.tokenizeAny(u8, rest, " \t\\");
                const path = it.next() orelse "";
                const next = eq(name, "nx");
                if (path.len == 0 or d.seen.contains(path) or any(path, &.{ "/sys/lib/tmac/tmac.cs", "/sys/lib/tmac/tmac.s" })) {
                    if (next) d.stop = true;
                    continue;
                }
                const copy = try d.a.dupe(u8, path);
                d.seen.put(d.a, copy, {}) catch |err| {
                    d.a.free(copy);
                    return err;
                };
                try d.file(copy, depth + 1);
                if (next) return;
            } else if (eq(name, "EQ")) {
                block = "EN";
                eqn_punct = 0;
                eqn_text = true;
            } else if (any(name, &.{ "TS", "TC", "T&" })) {
                block = if (ms) "TE" else "table";
            } else if (eq(name, "TE")) {
                d.table = false;
            } else if (!d.macro and any(name, &.{ "am", "de", "ig" })) {
                if (ms) block = "." else d.macro = true;
            } else if (eq(name, "PS")) {
                if (std.mem.findScalar(u8, rest, '<') == null) block = "PE";
            } else if (eq(name, "UX")) {
                try d.out.writeAll(if (d.word) "UNIX\n" else "UNIX ");
            } else if (ms and (any(name, &.{ "TL", "FS", "SH", "NH", "OK" }) or (d.mode == 's' and any(name, &.{ "AU", "AI" })))) {
                _ = input.next();
                skip = true;
            } else if (ms and (any(name, &.{ "NR", "ND", "AU", "AI" }) or (d.mode != 's' and any(name, &.{ "H ", "HU" })))) {
                continue;
            } else if (ms and eq(name, "ce")) {
                centered = 1;
                for (rest, 0..) |c, i| if (std.ascii.isDigit(c)) {
                    centered = @import("filesystem.zig").number(rest[i..], 10);
                    break;
                };
            } else if (ms and eq(name, "nf")) {
                block = "fi";
            } else if (ms and eq(name, "DS")) {
                block = "DE";
            } else if (ms and eq(name, "NS")) {
                block = "NE";
            } else if (ms and any(name, &.{ "KS", "KF" })) {
                block = "KE";
            } else if (ms and name[1] == 'L' and d.mode != 's') {
                if (d.mode == 'l' or name[0] == 'R') block = "LE" else try d.out.writeAll(" .");
            } else {
                const min: usize = if (ms and name[0] <= 'Z') 1 else 2;
                try d.emit(request[if (d.word and min == 2) 2 else 1..], true, min);
            }
        }
    }

    fn file(d: *Deroff, path: Str, depth: usize) !void {
        const data = Io.Dir.cwd().readFileAlloc(d.io, path, d.a, .unlimited) catch {
            if (d.mode != 0) {
                std.debug.print("deroff: Cannot open file {s} - quitting\n", .{path});
                d.failed = true;
                d.stop = true;
                return;
            }
            std.debug.print("Deroff: Cannot open file {s} - continuing\n", .{path});
            return;
        };
        defer d.a.free(data);
        try d.process(data, depth);
    }
};

fn usage() u8 {
    std.debug.print("usage: deroff [-nw_pi] [-m (m s l)] [file ...] \n", .{});
    return 1;
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var d = Deroff{ .io = io, .a = alloc, .out = out };
    defer {
        if (d.partial) |partial| alloc.free(partial);
        var it = d.seen.keyIterator();
        while (it.next()) |name| alloc.free(name.*);
        d.seen.deinit(alloc);
    }
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |c, next| switch (c) {
            'w' => d.word = true,
            '_' => {
                d.word = true;
                d.underscore = true;
            },
            'i' => d.ignore = true,
            'm' => {
                if (next < arg.len) d.mode = arg[next] else {
                    if (args.len == 0 or args[0].len == 0) return usage();
                    d.mode = args[0][0];
                    args = args[1..];
                }
                if (std.mem.findScalar(u8, "msl", d.mode) == null) return usage();
                break;
            },
            else => return usage(),
        };
    }
    if (args.len == 0) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        const data = try r.interface.allocRemaining(alloc, .unlimited);
        defer alloc.free(data);
        try d.process(data, 0);
    }
    for (args) |path| {
        if (d.stop) break;
        try d.file(path, 0);
    }
    return @intFromBool(d.failed);
}

test "deroff word filtering, underscores and escape removal" {
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var d = Deroff{ .io = std.testing.io, .a = std.testing.allocator, .out = &w, .word = true, .underscore = true };
    try d.process(".TH NAME 1\n.B bold\nword_one \\fItest\\fP.\n", 0);
    try std.testing.expectEqualStrings("NAME\nbold\nword_one\ntest\n", w.buffered());
}
