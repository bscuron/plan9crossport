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
    included: bool = false,
    continued: ?struct { prefix: Str, macro: bool, min: usize } = null,

    // Requests can begin in an included file and finish in its caller.
    skip_first: bool = false,
    block: Str = "",
    list_depth: usize = 0,
    centered: usize = 0,
    skip: bool = false,
    eqn_punct: u8 = 0,
    eqn_text: bool = false,
    display_equation: bool = false,
    macro: bool = false,
    table: bool = false,
    left: u8 = 0,
    right: u8 = 0,
    escapes: std.ArrayList(Escape) = .empty,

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

    const Escape = union(enum) { size, delimiter: u21 };

    fn take(s: Str, pos: *usize) ?u21 {
        const rune = utf.decode(s[pos.*..]) orelse return null;
        pos.* += rune.width;
        return rune.value;
    }

    // The C scanner shares a rune cursor across nested calls to backsl.
    // Its initial blank can become a dash, or a size escape can back up
    // over it and even over earlier text. Never back up before the line.
    fn back(buf: *Io.Writer.Allocating) void {
        const text = buf.written();
        if (text.len == 0) return;
        var i = text.len - 1;
        while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
        buf.shrinkRetainingCapacity(i);
    }

    // Use an explicit stack for nested escapes. Each delimited argument
    // resumes its own scan after all the escapes in it have returned.
    fn escape(d: *Deroff, s: Str, pos: *usize, macro: bool, buf: *Io.Writer.Allocating, continuing: bool) !bool {
        var last: u21 = '0';
        var scan = !continuing;
        if (scan) try buf.writer.writeByte(' ');
        while (true) {
            if (scan) {
                last = take(s, pos) orelse break;
                switch (last) {
                    '\\' => if (macro or d.macro) continue,
                    '"' => {
                        pos.* = s.len;
                        break;
                    },
                    's' => {
                        if (pos.* == s.len) {
                            // A bare size consumes the newline and skips
                            // digits on the next line, even inside a motion.
                            back(buf);
                            return true;
                        }
                        if (take(s, pos).? == '\\') {
                            try d.escapes.append(d.a, .size);
                            continue;
                        }
                        while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) pos.* += 1;
                        last = '0';
                        back(buf);
                    },
                    '$' => last = take(s, pos) orelse break,
                    'f', 'n', '*', '(' => {
                        if (last != '(') last = take(s, pos) orelse break;
                        if (last == '(') {
                            const first = take(s, pos) orelse break;
                            last = take(s, pos) orelse break;
                            if (d.mode != 0 and first == 'e' and last == 'm') {
                                back(buf);
                                try buf.writer.writeByte('-');
                            }
                        }
                    },
                    'b', 'x', 'v', 'h', 'w', 'o', 'l', 'L' => {
                        const delim = take(s, pos) orelse break;
                        try d.escapes.append(d.a, .{ .delimiter = delim });
                    },
                    else => {},
                }
            }
            scan = false;
            const frame = d.escapes.pop() orelse {
                if (last == '%') back(buf);
                return false;
            };
            switch (frame) {
                .size => back(buf),
                .delimiter => |delim| {
                    while (take(s, pos)) |r| {
                        last = r;
                        if (r == delim) break;
                        if (r == '\\') {
                            try d.escapes.append(d.a, frame);
                            scan = true;
                            break;
                        }
                    } else break;
                },
            }
        }
        // An unfinished escape consumes the newline in place of its slot.
        while (d.escapes.pop()) |frame| if (frame == .size) back(buf);
        back(buf);
        return false;
    }

    fn clean(d: *Deroff, s: Str, macro: bool, buf: *Io.Writer.Allocating, continuing: bool) !bool {
        var i: usize = 0;
        if (continuing and try d.escape(s, &i, macro, buf, true)) return true;
        while (i < s.len) {
            const c = s[i];
            i += 1;
            if (!d.included and c == d.left and c != 0) {
                var quoted = false;
                while (i < s.len) {
                    const ch = s[i];
                    i += 1;
                    if (ch == '\\' and i < s.len) i += 1 else if (ch == '"') quoted = !quoted else if (ch == d.right and !quoted) break;
                }
                try buf.writer.writeAll(if (d.mode != 0) " x" else " ");
            } else if (c == '\\') {
                if (try d.escape(s, &i, macro, buf, false)) return true;
            } else if (d.table and c == 'T' and i < s.len and (s[i] == '{' or s[i] == '}')) {
                i += 1;
                try buf.writer.writeByte(' ');
            } else try buf.writer.writeByte(c);
        }
        return false;
    }

    fn emit(d: *Deroff, line: Str, macro: bool, min: usize) !void {
        var buf = Io.Writer.Allocating.init(d.a);
        defer buf.deinit();
        const continuing = d.continued != null;
        if (d.continued) |prev| {
            try buf.writer.writeAll(prev.prefix);
            d.a.free(prev.prefix);
            d.continued = null;
        }
        if (try d.clean(line, macro, &buf, continuing)) {
            d.continued = .{ .prefix = try buf.toOwnedSlice(), .macro = macro, .min = min };
            return;
        }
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

    // .nx returns a replacement filename owned by seen. Only .so
    // pushes the current input and increases the nesting level.
    fn process(d: *Deroff, text: Str, depth: usize) anyerror!?Str {
        const was_included = d.included;
        defer d.included = was_included;
        d.included = depth != 0;
        if (depth > 64) return error.TooManyIncludes;
        var input = std.mem.splitScalar(u8, text, '\n');
        const ms = d.mode != 0;
        while (input.next()) |raw| {
            if (d.stop) return null;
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
            if (d.continued) |prev| {
                try d.emit(std.mem.trimStart(u8, line, "0123456789"), prev.macro, prev.min);
                continue;
            }
            const command = line.len > 0 and (line[0] == '.' or line[0] == '\'');
            const request = if (command) std.mem.trimStart(u8, line[1..], " \t") else "";
            const name = request[0..@min(2, request.len)];
            const rest = request[name.len..];
            if (d.skip_first) {
                d.skip_first = false;
                continue;
            }
            if (d.centered != 0) {
                if (!std.mem.startsWith(u8, line, ".")) {
                    d.centered -= 1;
                } else if ((eq(name, "ce") and std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " "), "0")) or
                    (name.len > 0 and name[0] == 'P') or (name.len > 1 and name[1] == 'P')) d.centered = 0;
                continue;
            }
            if (d.block.len != 0) {
                if (eq(d.block, ".")) {
                    if (std.mem.startsWith(u8, line, "..") and !std.mem.startsWith(u8, line, "...")) d.block = "";
                    continue;
                }
                if (eq(d.block, "]")) {
                    if (std.mem.startsWith(u8, line, ".]")) {
                        if (punct(line[line.len - 1])) try d.out.print(" {c}", .{line[line.len - 1]});
                        d.block = "";
                    }
                    continue;
                }
                if (eq(d.block, "DE") and eq(name, "EQ")) {
                    d.block = "EN";
                    d.display_equation = true;
                    d.eqn_punct = 0;
                    d.eqn_text = true;
                    continue;
                }
                if (eq(d.block, "LE")) {
                    if (name.len == 2 and name[1] == 'L') d.list_depth += 1;
                    if (eq(name, "LE") and d.list_depth > 0) {
                        d.list_depth -= 1;
                        continue;
                    }
                }
                if (eq(d.block, "fi") and (any(name, &.{ "P", "H" }) or
                    (d.mode == 's' and name.len == 2 and name[1] == 'P') or
                    (d.mode != 's' and eq(name, "HU"))))
                {
                    d.block = "";
                    continue;
                }
                if (eq(d.block, "table")) {
                    if (std.mem.findScalar(u8, line, '.') != null) {
                        d.table = true;
                        d.block = "";
                    }
                } else if (eq(d.block, name)) {
                    if (eq(d.block, "EN") and ms and d.eqn_text) {
                        try d.out.writeAll("x ");
                        if (d.eqn_punct != 0) try d.out.print("{c}\n", .{d.eqn_punct});
                    } else if (ms and any(d.block, &.{ "DE", "NE", "KE", "PE", "fi", "LE" })) try d.out.writeAll(if (d.display_equation) "\n" else " .\n");
                    d.block = if (d.display_equation and eq(d.block, "EN")) "DE" else "";
                    if (d.block.len == 0) d.display_equation = false;
                } else if (eq(d.block, "EN")) {
                    if (std.mem.startsWith(u8, line, "delim")) {
                        const pair = std.mem.trimStart(u8, line[5..], " ");
                        if (pair.len >= 2 and !eq(pair, "off")) {
                            d.left = pair[0];
                            d.right = pair[1];
                        } else d.left = 0;
                        d.eqn_text = false;
                    } else {
                        const trimmed = std.mem.trimEnd(u8, line, " ");
                        if (trimmed.len > 0) {
                            const c = trimmed[trimmed.len - 1];
                            d.eqn_punct = if (punct(c)) c else 0;
                        }
                    }
                } else if (eq(d.block, "PE") and !ms) try d.pic(line);
                continue;
            }
            if (d.skip) {
                if (name.len == 0 or name[0] > 'Z') continue;
                d.skip = false;
            }
            if (!command) {
                try d.emit(line, false, 0);
                continue;
            }
            if (ms and std.mem.startsWith(u8, name, "[")) {
                d.block = "]";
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
            if (name.len > 0 and name[0] == '.') d.macro = false;
            if (name.len < 2 or any(name, &.{ "\\\"", "tm", "hw" })) continue;
            if (any(name, &.{ "so", "nx" })) {
                if (d.ignore) continue;
                // getfname skips only spaces. A tab or backslash ends
                // the name even when it is the first non-space character.
                const arg = std.mem.trimStart(u8, rest, " ");
                const path = arg[0 .. std.mem.findAny(u8, arg, " \t\\\x00") orelse arg.len];
                const next = eq(name, "nx");
                const directory = if (Io.Dir.cwd().statFile(d.io, path, .{})) |st| st.kind == .directory else |_| false;
                if (path.len == 0 or directory or d.seen.contains(path) or any(path, &.{ "/sys/lib/tmac/tmac.cs", "/sys/lib/tmac/tmac.s" })) {
                    if (next) d.stop = true;
                    continue;
                }
                const copy = try d.a.dupe(u8, path);
                d.seen.put(d.a, copy, {}) catch |err| {
                    d.a.free(copy);
                    return err;
                };
                if (next) return copy;
                try d.file(copy, depth + 1);
            } else if (!d.included and eq(name, "EQ")) {
                d.block = "EN";
                d.eqn_punct = 0;
                d.eqn_text = true;
            } else if (!d.included and any(name, &.{ "TS", "TC", "T&" })) {
                d.block = if (ms) "TE" else "table";
            } else if (eq(name, "TE")) {
                d.table = false;
            } else if (!d.macro and any(name, &.{ "am", "de", "ig" })) {
                if (ms) d.block = "." else d.macro = true;
            } else if (eq(name, "PS")) {
                const external = if (ms) std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " "), "<") else std.mem.findScalar(u8, rest, '<') != null;
                if (!external) d.block = "PE";
            } else if (eq(name, "UX")) {
                try d.out.writeAll(if (d.word) "UNIX\n" else "UNIX ");
            } else if (ms and (any(name, &.{ "TL", "FS", "SH", "NH", "OK" }) or (d.mode == 's' and any(name, &.{ "AU", "AI" })))) {
                d.skip_first = true;
                d.skip = true;
            } else if (ms and (any(name, &.{ "NR", "ND", "AU", "AI" }) or (d.mode != 's' and any(name, &.{ "H ", "HU" })))) {
                continue;
            } else if (ms and eq(name, "ce")) {
                d.centered = 1;
                for (rest, 0..) |c, i| if (std.ascii.isDigit(c)) {
                    d.centered = @import("filesystem.zig").number(rest[i..], 10);
                    // sce consumes one character past the count. Any
                    // remaining arguments take up a centered input line.
                    var end = i + 1;
                    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
                    if (end < rest.len) {
                        if (d.centered > 0) d.centered -= 1 else try d.emit(rest[end + 1 ..], false, 0);
                    }
                    break;
                };
            } else if (ms and eq(name, "nf")) {
                d.block = "fi";
            } else if (ms and eq(name, "DS")) {
                d.block = "DE";
            } else if (ms and eq(name, "NS")) {
                d.block = "NE";
            } else if (ms and any(name, &.{ "KS", "KF" })) {
                d.block = "KE";
            } else if (ms and name[1] == 'L' and d.mode != 's') {
                if (d.mode == 'l' or name[0] == 'R') d.block = "LE" else try d.out.writeAll(" .");
            } else {
                const min: usize = if (ms and name[0] <= 'Z') 1 else 2;
                try d.emit(request[if (d.word and min == 2) 2 else 1..], true, min);
            }
        }
        return null;
    }

    fn file(d: *Deroff, initial: Str, depth: usize) !void {
        var path = initial;
        while (true) {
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
            path = try d.process(data, depth) orelse return;
        }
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
        if (d.continued) |prev| alloc.free(prev.prefix);
        var it = d.seen.keyIterator();
        while (it.next()) |name| alloc.free(name.*);
        d.seen.deinit(alloc);
        d.escapes.deinit(alloc);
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
        if (try d.process(data, 0)) |replacement| try d.file(replacement, 0);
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
    _ = try d.process(".TH NAME 1\n.B bold\nword_one \\fItest\\fP.\n", 0);
    try std.testing.expectEqualStrings("NAME\nbold\nword_one\ntest\n", w.buffered());
}

test "deroff display and incomplete size escape continue across input boundaries" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var d = Deroff{ .io = std.testing.io, .a = std.testing.allocator, .out = &out, .mode = 's' };
    _ = try d.process("before\n.DS\nhidden\n", 1);
    _ = try d.process("also hidden\n.DE\nword\\s\n", 0);
    _ = try d.process("12more\n", 0);
    try std.testing.expectEqualStrings("before\n .\nwordmore\n", out.buffered());
}

test "deroff nested widths, sizes and shared motion delimiters" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var d = Deroff{ .io = std.testing.io, .a = std.testing.allocator, .out = &out, .mode = 's' };
    defer d.escapes.deinit(d.a);
    _ = try d.process("one\\h'abc\\w'def'ghi'end\ntwo\\s\\n(xxend\nthree\\hλabc\\(emλend\n", 0);
    _ = try d.process("four\\h'abc\\s\n", 0);
    _ = try d.process("12def'end\n", 0);
    try std.testing.expectEqualStrings("one end\ntwoend\nthree-end\nfourend\n", out.buffered());
}
