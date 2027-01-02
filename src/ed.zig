const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const utf = @import("utf.zig");
const regexp = @import("regexp.zig");
const Env = std.process.Environ.Map;
const line_size = 4096; // LBSIZE in ed.c, in runes

fn take(s: *Str, c: u8) bool {
    if (s.len == 0 or s.*[0] != c) return false;
    s.* = s.*[1..];
    return true;
}

// getnum accumulates in a signed 32-bit int for addresses, browse
// page sizes and numbered substitutions.
fn digits(s: *Str) ?i32 {
    var n: i32 = 0;
    if (s.len == 0 or !std.ascii.isDigit(s.*[0])) return null;
    while (s.len != 0 and std.ascii.isDigit(s.*[0])) {
        n = n *% 10 +% (s.*[0] - '0');
        s.* = s.*[1..];
    }
    return n;
}

fn delimiter(s: *Str) !Str {
    const r = utf.decode(s.*) orelse return error.Syntax;
    const d = s.*[0..r.width];
    s.* = s.*[r.width..];
    return d;
}
fn delimited(s: *Str, delim: Str) Str {
    const text = s.*;
    while (s.len != 0 and !std.mem.startsWith(u8, s.*, delim)) {
        _ = take(s, '\\');
        if (utf.decode(s.*)) |r| s.* = s.*[r.width..];
    }
    return text[0 .. text.len - s.len];
}
fn takeDelimiter(s: *Str, d: Str) bool {
    if (!std.mem.startsWith(u8, s.*, d)) return false;
    s.* = s.*[d.len..];
    return true;
}
fn escapedNewline(line: Str) bool {
    return (line.len - std.mem.trimEnd(u8, line, "\\").len) % 2 == 1;
}

fn runes(text: Str) usize {
    var rest = text;
    var n: usize = 0;
    while (utf.decode(rest)) |c| {
        n += 1;
        rest = rest[c.width..];
    }
    return n;
}

// callunix tests the offset before writing a complete rune into its
// 512-byte buffer, then passes the NUL-terminated prefix to rc.
fn shellText(text: Str) Str {
    var n: usize = 0;
    while (n < 512 - 6) {
        const r = utf.decode(text[n..]) orelse break;
        if (r.value == 0) break;
        n += r.width;
    }
    return text[0..n];
}

// putchr wraps by display column but flushes by buffered byte count.
// putshst resets the column after any number prefix, not before it.
const Listing = struct {
    const limit = 70 - 6; // LINELEN - BELL
    column: usize = 0,
    pending: usize = 0,

    fn write(l: *Listing, w: *Io.Writer, line: Str) !void {
        var s = line;
        while (utf.decode(s)) |c| {
            if (l.column > limit) {
                try w.writeAll("\\\n\t");
                l.column = 8;
                l.pending += 3;
            }
            var buf: [16]u8 = undefined;
            const text: Str = switch (c.value) {
                8 => "\\b",
                '\t' => "\\t",
                '\\' => "\\\\",
                32...91, 93...126 => s[0..1],
                128...65535 => try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c.value}),
                65536...0x10ffff => try std.fmt.bufPrint(&buf, "\\U{x:0>8}", .{c.value}),
                else => try std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c.value}),
            };
            try w.writeAll(text);
            l.column += text.len;
            l.pending += text.len;
            if (l.pending >= limit) l.pending = 0;
            s = s[c.width..];
        }
    }
};

const Line = struct {
    id: usize,
    text: Str,
    selected: bool = false,

    // ed stores the global-selection bit in the low bit of a rune
    // offset. Reading another pending line therefore skips its first rune.
    fn read(line: Line) Str {
        if (line.selected) {
            if (utf.decode(line.text)) |r| return line.text[r.width..];
        }
        return line.text;
    }
};
const Undo = struct { before: Line, after: usize };
const Editor = struct {
    io: Io,
    a: Allocator,
    gpa: Allocator,
    env: *const Env,
    out: *Io.Writer,
    stdout: *Io.Writer,
    verbose: bool = true,
    saved: Str = "",
    lines: std.ArrayList(Line) = .empty,
    dot: usize = 0,
    counter: usize = 0,
    marks: [26]usize = @splat(0),
    changed: bool = false,
    re: ?regexp.EditorMatcher = null,
    previous: ?Undo = null,
    page: usize = 20,
    browse_mode: u8 = 'p',
    list_column: usize = 0,
    quitting: bool = false,
    command_newline: bool = true,
    seekable: bool = false,
    failed_path: Str = "",

    fn make(e: *Editor, text: Str) Line {
        e.counter += 1;
        return .{ .id = e.counter, .text = text };
    }

    // putst decodes even incomplete final bytes with chartorune.
    // Keep the original savedfile bytes for subsequent file operations.
    fn printName(e: *Editor, name: Str) !void {
        e.list_column = 0;
        var rest = name;
        while (utf.decode(rest)) |r| {
            try utf.write(e.out, r.value);
            rest = rest[r.width..];
        }
        try e.out.writeByte('\n');
    }

    fn reportError(e: *Editor) !void {
        try e.out.writeByte('?');
        try e.printName(e.failed_path);
        e.failed_path = "";
    }

    fn print(e: *Editor, first: usize, last: usize, mode: u8) !void {
        if (first == 0 or first > last or last > e.lines.items.len) return error.Address;
        for (e.lines.items[first - 1 .. last], first..) |line, i| {
            const text = line.read();
            if (mode == 'l' or mode == 'N') {
                var list: Listing = .{ .column = e.list_column };
                if (mode == 'N') {
                    var buf: [32]u8 = undefined;
                    try list.write(e.out, try std.fmt.bufPrint(&buf, "{d}\t", .{i}));
                }
                list.column = 0;
                try list.write(e.out, text);
                if (list.pending != 0 and std.mem.endsWith(u8, text, " ")) try e.out.writeAll("\\n");
                e.list_column = list.column;
            } else {
                e.list_column = 0;
                if (mode == 'n') try e.out.print("{d}\t", .{i});
                try e.out.writeAll(text);
            }
            try e.out.writeByte('\n');
        }
        e.dot = last;
    }

    // Bgetrune pushes back excess bytes after malformed input. getchr
    // consumes all bytes read to satisfy fullrune, even on a bad lead.
    fn readRune(reader: *Io.Reader, file: bool) !?utf.Rune {
        if (file) return utf.read(reader) catch null;
        var bytes: [4]u8 = undefined;
        bytes[0] = reader.takeByte() catch |err| if (err == error.EndOfStream) return null else return err;
        const n = utf.required(bytes[0]);
        for (bytes[1..n]) |*b|
            b.* = reader.takeByte() catch |err| if (err == error.EndOfStream) return null else return err;
        return utf.decode(bytes[0..n]);
    }

    // Command text also goes through getchr. A bad lead can consume
    // the following newline, so splitting on raw bytes changes commands.
    fn readLine(e: *Editor, reader: *Io.Reader) !?Str {
        var w = Io.Writer.Allocating.init(e.a);
        e.command_newline = true;
        while (try readRune(reader, false)) |r| {
            if (r.value == '\n') return w.written();
            try utf.write(&w.writer, r.value);
        }
        e.command_newline = false;
        return if (w.written().len == 0) null else w.written();
    }

    // newline() accepts bare EOF, but after a display suffix the
    // reference explicitly requires a newline.
    fn validSuffix(e: *Editor, s: Str) bool {
        return s.len == 0 or (e.command_newline and s.len == 1 and std.mem.findScalar(u8, "pln", s[0]) != null);
    }

    fn inputLines(e: *Editor, reader: *Io.Reader, start: usize, remove: usize, file: bool) !void {
        var new: std.ArrayList(Line) = .empty;
        var total: usize = 0;
        var overflow = false;
        const limit: usize = if (file) line_size else line_size - 2;
        while (true) {
            var line = Io.Writer.Allocating.init(e.a);
            var n: usize = 0;
            while (try readRune(reader, file)) |r| {
                if (r.value == '\n') break;
                if (!file and r.value == 0) continue;
                n += 1;
                // gety reserves two spare runes and checks after storing.
                // getfile checks before storing the terminating newline.
                if (n >= limit) {
                    overflow = true;
                    if (file) {
                        if (n > limit) break;
                    } else {
                        _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
                            error.EndOfStream => 0,
                            else => return err,
                        };
                        break;
                    }
                } else try utf.write(&line.writer, r.value);
            } else {
                if (!file or n == 0) break;
                e.list_column = 0;
                try e.out.writeAll("'\\n' appended\n");
            }
            if (overflow) break;
            const text = line.written();
            if (!file and std.mem.eql(u8, text, ".")) break;
            try new.append(e.a, e.make(std.mem.sliceTo(text, 0)));
            total += n + 1;
        }
        const had_lines = e.lines.items.len != 0;
        try e.lines.replaceRange(e.a, start, remove, new.items);
        e.dot = start + new.items.len;
        if (remove > 0 or new.items.len > 0) e.changed = true;
        if (overflow) return error.LineTooLong;
        if (file) {
            e.changed = had_lines;
            if (e.verbose) try e.out.print("{d}\n", .{total});
        }
    }

    fn readFile(e: *Editor, path: Str, after: usize) !void {
        const f = Io.Dir.cwd().openFile(e.io, path, .{}) catch {
            e.failed_path = path;
            return error.OpenFailed;
        };
        defer f.close(e.io);
        var buf: [8192]u8 = undefined;
        var reader = f.readerStreaming(e.io, &buf);
        try e.inputLines(&reader.interface, after, 0, true);
    }

    fn writeFile(e: *Editor, path: Str, first: usize, last: usize, append: bool) !void {
        const pipe = std.mem.eql(u8, path, "/dev/stdout");
        const f = if (pipe) Io.File.stdout() else Io.Dir.cwd().createFile(e.io, path, .{ .truncate = !append }) catch {
            e.failed_path = path;
            return error.OpenFailed;
        };
        defer if (!pipe) f.close(e.io);
        var buf: [8192]u8 = undefined;
        var writer = f.writerStreaming(e.io, &buf);
        if (append and !pipe) try e.io.vtable.fileSeekTo(e.io.userdata, f, (try f.stat(e.io)).size);
        const w = if (pipe) e.stdout else &writer.interface;
        var count: usize = 0;
        for (e.lines.items[first -| 1..last]) |line| {
            try w.print("{s}\n", .{line.read()});
            count += runes(line.read()) + 1;
        }
        try w.flush();
        if (e.verbose) try e.out.print("{d}\n", .{count});
        if (first <= 1 and last == e.lines.items.len) e.changed = false;
    }

    fn compile(e: *Editor, s: *Str, delim: Str) !void {
        const pattern = delimited(s, delim);
        if (!takeDelimiter(s, delim) and !e.command_newline) return error.Syntax;
        if (pattern.len > 0) {
            if (e.re) |*old| old.deinit();
            e.re = null;
            if (pattern.len > 256 or escapedNewline(pattern)) return error.Syntax;
            e.re = try regexp.EditorMatcher.init(e.gpa, pattern, .{ .libregexp = true });
        }
        if (e.re == null) return error.NoPattern;
    }

    fn address(e: *Editor, s: *Str) !?usize {
        const len = e.lines.items.len;
        var addr = e.dot;
        var given = false;
        var negative = false;
        var pending = false;
        while (true) {
            s.* = std.mem.trimStart(u8, s.*, " \t");
            if (digits(s)) |n| {
                if (!given) addr = 0;
                const delta = if (negative) -%n else n;
                addr = if (delta < 0) std.math.sub(usize, addr, @abs(delta)) catch return error.Address else addr +| @abs(delta);
            } else if (take(s, '$')) {
                if (given) return error.Address;
                addr = len;
            } else if (take(s, '.')) {
                if (given) return error.Address;
            } else if (take(s, '\'')) {
                if (given or s.len == 0 or !std.ascii.isLower(s.*[0])) return error.Address;
                const id = e.marks[s.*[0] - 'a'];
                s.* = s.*[1..];
                for (e.lines.items, 1..) |line, i| {
                    if (line.id == id) {
                        addr = i;
                        break;
                    }
                } else return error.Address;
            } else if (s.len > 0 and (s.*[0] == '/' or s.*[0] == '?')) {
                const delim = s.*[0];
                s.* = s.*[1..];
                try e.compile(s, if (delim == '/') "/" else "?");
                const back = (delim == '?') != negative;
                for (0..len) |_| {
                    addr = if (back) if (addr <= 1) len else addr - 1 else if (addr == len) 1 else addr + 1;
                    if (try e.re.?.find(e.lines.items[addr - 1].read(), 0) != null) break;
                } else return error.Address;
            } else {
                // A sign without a following number or search means one.
                if (pending) {
                    addr = if (negative) std.math.sub(usize, addr, 1) catch return error.Address else addr +| 1;
                    if (addr > len) return error.Address;
                }
                if (s.len == 0 or std.mem.findScalar(u8, "+-^", s.*[0]) == null) return if (given) addr else null;
                negative = s.*[0] != '+';
                s.* = s.*[1..];
                pending = true;
                given = true;
                continue;
            }
            if (addr > len) return error.Address;
            given = true;
            negative = false;
            pending = false;
        }
    }

    // compsub stores an ESCFLG rune before each quoted character.
    // A literal U+FFFF therefore acts as an escape in dosub too.
    const escape_flag = "\u{ffff}";

    fn compileReplacement(e: *Editor, source: Str) !Str {
        if (std.mem.findScalar(u8, source, '\\') == null) return source;
        var rest = source;
        var result = Io.Writer.Allocating.init(e.a);
        while (rest.len != 0) {
            if (take(&rest, '\\')) try result.writer.writeAll(escape_flag);
            try result.writer.writeAll(try delimiter(&rest));
        }
        return result.written();
    }

    fn replacementPart(rhs: *Str, line: Str, groups: []const ?regexp.Span) !Str {
        var index: usize = 0;
        if (!take(rhs, '&')) {
            if (!takeDelimiter(rhs, escape_flag)) return delimiter(rhs);
            if (rhs.len == 0) return "\x00";
            // ed reserves only slots 1..8. Escaped 0 and 9 are literals.
            if (rhs.*[0] < '1' or rhs.*[0] > '8') return delimiter(rhs);
            index = rhs.*[0] - '0';
            rhs.* = rhs.*[1..];
        }
        const capture = groups[index] orelse return error.NoMatch;
        return line[capture.start..capture.end];
    }

    // global() removes only the backslash quoting a physical newline,
    // then terminates the script with a newline for gettty and commands.
    fn globalScript(e: *Editor, initial: Str, input: *Io.Reader) !Str {
        var script = Io.Writer.Allocating.init(e.a);
        var line = initial;
        var count: usize = 0;
        while (true) {
            if (!e.command_newline) return error.Syntax;
            count += runes(line);
            if (count >= 256 - 2) return error.Syntax;
            const more = escapedNewline(line);
            try script.writer.writeAll(line[0 .. line.len - @intFromBool(more)]);
            if (count == 0) try script.writer.writeByte('p');
            try script.writer.writeByte('\n');
            if (!more) return script.written();
            line = try e.readLine(input) orelse return error.Syntax;
        }
    }

    fn replacementText(e: *Editor, s: *Str, delim: Str, input: *Io.Reader, global_cmd: bool) !Str {
        var text = Io.Writer.Allocating.init(e.a);
        var count: usize = 0;
        while (true) {
            const part = delimited(s, delim);
            count += runes(part);
            if (count >= line_size / 4) return error.Syntax;
            // compsub accepts an unescaped newline inside a global
            // script, except for the final newline added by global().
            const in_script = global_cmd and input.bufferedLen() != 0;
            const more = s.len == 0 and (escapedNewline(part) or in_script);
            if (!more and text.written().len == 0) return part;
            try text.writer.writeAll(part);
            if (!more) return text.written();
            count += 1;
            if (count >= line_size / 4) return error.Syntax;
            try text.writer.writeByte('\n');
            s.* = try e.readLine(input) orelse return error.Syntax;
        }
    }

    fn substitute(e: *Editor, s: *Str, input: *Io.Reader, first: usize, last: usize, global_cmd: bool) !bool {
        const nth = digits(s) orelse 0;
        if (s.len == 0) return error.Syntax;
        const delim = try delimiter(s);
        if (delim[0] == ' ') return error.Syntax;
        try e.compile(s, delim);
        const replacement = try e.compileReplacement(try e.replacementText(s, delim, input, global_cmd));
        const print_after = !takeDelimiter(s, delim);
        if (print_after and !e.command_newline) return error.Syntax;
        const all = take(s, 'g');
        if (!e.validSuffix(s.*)) return error.Syntax;
        var changed = false;
        var offset: usize = 0;
        for (first - 1..last) |original| {
            const i = original + offset;
            const line = e.lines.items[i];
            const text = line.read();
            var w = Io.Writer.Allocating.init(e.a);
            var length = runes(text);
            var at: usize = 0;
            var start: usize = 0;
            var remaining = nth;
            var matched = false;
            while (true) {
                // dosub resumes in the edited line. Deleting its prefix
                // or inserting a newline can expose a new ^ at loc2.
                const prefix = w.written();
                const bol = start == at and (prefix.len == 0 or prefix[prefix.len - 1] == '\n');
                const base = if (bol) start else 0;
                const subject = text[base..];
                const match = try e.re.?.find(subject, start - base) orelse break;
                var span = match.groups[0].?;
                span.start += base;
                span.end += base;
                // A skipped empty match leaves loc2 unchanged, so the
                // same match satisfies all remaining skipped occurrences.
                matched = true;
                remaining -%= 1;
                if (remaining > 0 and span.start == span.end) remaining = 0;
                if (remaining <= 0) {
                    try w.writer.writeAll(text[at..span.start]);
                    // dosub checks each intermediate line, including the
                    // untouched suffix, before looking for the next match.
                    length -= runes(text[span.start..span.end]);
                    var rhs = replacement;
                    // dosub stops at NUL. A quoted NUL passes into the
                    // edited line and terminates it instead, in putline.
                    while (rhs.len != 0 and rhs[0] != 0) {
                        const part = try replacementPart(&rhs, subject, &match.groups);
                        length += runes(part);
                        if (length >= line_size) return error.LineTooLong;
                        try w.writer.writeAll(part);
                    }
                    at = span.end;
                    if (!all) break;
                }
                start = span.end;
                if (span.start == span.end) {
                    if (start == text.len) break;
                    start += utf.decode(text[start..]).?.width;
                }
            }
            // substitute tests the signed counter again after the
            // final match, even when a global replacement wrapped it.
            if (!matched or remaining > 0) continue;
            try w.writer.writeAll(text[at..]);
            var parts = std.mem.splitScalar(u8, std.mem.sliceTo(w.written(), 0), '\n');
            const updated = e.make(parts.next().?);
            // Marks follow the new record. Undo restores only the old
            // record, leaving the marks on the discarded substitution.
            for (&e.marks) |*mark| {
                if (mark.* == line.id) mark.* = updated.id;
            }
            e.previous = .{ .before = .{ .id = line.id, .text = line.text }, .after = updated.id };
            e.lines.items[i] = updated;
            e.dot = i + 1;
            while (parts.next()) |part| {
                try e.lines.insert(e.a, e.dot, e.make(part));
                e.dot += 1;
                offset += 1;
            }
            changed = true;
            e.changed = true;
        }
        if (!changed and !global_cmd) return error.NoMatch;
        return print_after;
    }

    // gdelete in ed.c compacts the buffer starting at the first
    // selected line. Only subsequent deletions move dot to the gap.
    fn globalDelete(e: *Editor) void {
        const lines = e.lines.items;
        var dest: usize = 0;
        for (lines, 0..) |line, i| {
            if (line.selected) {
                if (dest != i) e.dot = dest + 1;
            } else {
                if (dest != i) lines[dest] = line;
                dest += 1;
            }
        }
        if (dest == lines.len) return;
        e.lines.items.len = dest;
        e.dot = @min(e.dot, dest);
        e.changed = true;
    }

    fn command(e: *Editor, text: Str, input: *Io.Reader, global_cmd: bool) anyerror!void {
        var s = text;
        var addr = try e.address(&s);
        var given = addr != null;
        var first = addr orelse e.dot;
        var last = first;
        const len = e.lines.items.len;
        var separator: u8 = 0;
        while (s.len != 0 and (s[0] == ',' or s[0] == ';')) {
            if (separator == ',') return error.Address;
            separator = s[0];
            s = s[1..];
            first = addr orelse @min(1, len);
            if (separator == ';') e.dot = first;
            addr = try e.address(&s);
            last = addr orelse len;
            if (separator == ';' and s.len == 0) first = last;
            given = true;
        }
        if (s.len == 0 and !e.command_newline) return;
        if (first > last) return error.Address;
        if (s.len == 0) {
            if (!given) {
                first = e.dot + 1;
                last = first;
            }
            return e.print(first, last, 'p');
        }
        const op = s[0];
        s = s[1..];
        if (!given and std.mem.findScalar(u8, "gwWvr=", op) != null) {
            first = @min(1, len);
            last = len;
        }
        if (first == 0 and std.mem.findScalar(u8, "bcdjklnpmPstux", op) != null) return error.Address;
        if (first == 0 and len != 0 and std.mem.findScalar(u8, "gvwW", op) != null) return error.Address;
        if (op == 'E' or op == 'Q') e.changed = false;
        if (given and std.mem.findScalar(u8, "eEfqQ!", op) != null) return error.Address;
        if (std.mem.findScalar(u8, "aciudjplnPqQ=", op) != null and !e.validSuffix(s)) return error.Syntax;
        var suffix: u8 = 0;
        switch (op) {
            'p', 'P', 'l', 'n' => {
                const mode = if (s.len != 0 and s[0] != 'p') s[0] else op;
                const numbered_list = (op == 'n' and mode == 'l') or (op == 'l' and mode == 'n');
                return e.print(first, last, if (numbered_list) 'N' else mode);
            },
            '=' => {
                if (std.mem.eql(u8, s, "l")) {
                    var list: Listing = .{ .column = e.list_column };
                    var buf: [32]u8 = undefined;
                    try list.write(e.out, try std.fmt.bufPrint(&buf, "{d}", .{last}));
                    try e.out.writeByte('\n');
                } else try e.out.print("{d}\n", .{last});
            },
            'a', 'i', 'c' => {
                if (op == 'i' and given and first == 0) return error.Address;
                const start = if (op == 'a') last else if (op == 'i') last -| 1 else first -| 1;
                try e.inputLines(input, start, if (op == 'c') last - start else 0, false);
            },
            'd' => {
                try e.lines.replaceRange(e.a, first - 1, last - first + 1, &.{});
                e.dot = @min(first, e.lines.items.len);
                e.changed = true;
            },
            'j' => {
                if (!given) last += 1;
                if (last > len) return error.Address;
                var w = Io.Writer.Allocating.init(e.a);
                var length: usize = 0;
                for (e.lines.items[first - 1 .. last]) |line| {
                    length += runes(line.read());
                    if (length > line_size - 2) return error.LineTooLong;
                    try w.writer.writeAll(line.read());
                }
                try e.lines.replaceRange(e.a, first - 1, last - first + 1, &.{e.make(w.written())});
                e.dot = first;
                e.changed = true;
            },
            'k' => {
                if (s.len == 0 or !std.ascii.isLower(s[0])) return error.Syntax;
                if (!e.validSuffix(s[1..])) return error.Syntax;
                e.marks[s[0] - 'a'] = e.lines.items[last - 1].id;
                s = s[1..];
            },
            'b' => {
                const back = take(&s, '-');
                if (!back) _ = take(&s, '+');
                if (digits(&s)) |n| if (n > 0) {
                    e.page = @intCast(n);
                };
                if (!e.validSuffix(s)) return error.Syntax;
                if (s.len > 0) e.browse_mode = s[0];
                return e.print(if (back) @max(1, last -| e.page) else last, if (back) last else @min(len, last +| e.page), e.browse_mode);
            },
            't', 'm' => {
                var dest = try e.address(&s) orelse return error.Address;
                if (!e.validSuffix(s)) return error.Syntax;
                if (op == 'm') {
                    for (e.lines.items[first - 1 .. last]) |*line| line.selected = false;
                    if (dest >= first and dest <= last) return error.Address;
                    if (dest == first - 1) {
                        e.dot = last;
                        if (s.len != 0) try e.print(last, last, s[0]);
                        return;
                    }
                }
                const copy = try e.a.dupe(Line, e.lines.items[first - 1 .. last]);
                if (op == 'm') {
                    try e.lines.replaceRange(e.a, first - 1, copy.len, &.{});
                    if (dest > last) dest -= copy.len;
                } else for (copy) |*line| {
                    line.* = e.make(line.read());
                }
                try e.lines.insertSlice(e.a, dest, copy);
                e.dot = dest + copy.len;
                e.changed = true;
            },
            's' => if (try e.substitute(&s, input, first, last, global_cmd)) {
                suffix = 'p';
            },
            'u' => {
                const old = e.previous orelse return error.NoUndo;
                if (e.lines.items[last - 1].id != old.after) return error.NoUndo;
                e.lines.items[last - 1] = old.before;
                e.previous = null;
                e.dot = last;
            },
            'g', 'v' => {
                if (global_cmd or s.len == 0) return error.Syntax;
                const delim = try delimiter(&s);
                try e.compile(&s, delim);
                const script = std.mem.sliceTo(try e.globalScript(s, input), 0);
                for (e.lines.items, 1..) |*line, i| line.selected = i >= first and i <= last and ((try e.re.?.find(line.text, 0) != null) == (op == 'g'));
                if (std.mem.eql(u8, script, "d\n")) return e.globalDelete();
                while (!e.quitting) {
                    for (e.lines.items, 1..) |*line, i| {
                        if (!line.selected) continue;
                        line.selected = false;
                        e.dot = i;
                        var commands = Io.Reader.fixed(script);
                        while (try e.readLine(&commands)) |sub| try e.command(sub, &commands, true);
                        break;
                    } else break;
                }
                return;
            },
            'e', 'E', 'r', 'f', 'w', 'W' => {
                if (op == 'e' and e.verbose and e.changed) {
                    e.changed = false;
                    return error.Modified;
                }
                const quit_mode = if ((op == 'w' or op == 'W') and s.len != 0 and (s[0] == 'q' or s[0] == 'Q')) blk: {
                    const q = s[0];
                    s = s[1..];
                    break :blk q;
                } else 0;
                if (s.len > 0 and (!e.command_newline or s[0] != ' ')) return error.Syntax;
                var path = if (s.len == 0) e.saved else std.mem.trimStart(u8, s, " ");
                if (s.len != 0) {
                    if (path.len == 0 or std.mem.findScalar(u8, path, ' ') != null) return error.Syntax;
                    // filename() tests the byte offset before encoding each rune.
                    var pos: usize = 0;
                    while (utf.decode(path[pos..])) |r| {
                        if (pos >= 122) return error.Syntax;
                        pos += r.width;
                    }
                    // filename validates the entire field before passing
                    // the NUL-terminated bytes to savedfile and open.
                    path = std.mem.sliceTo(path, 0);
                }
                if (path.len == 0 and op != 'f') return error.NoFile;
                if (e.saved.len == 0 or op == 'e' or op == 'E' or op == 'f') e.saved = path;
                if (op == 'f') return e.printName(path);
                if (op == 'e' or op == 'E') {
                    e.lines.clearRetainingCapacity();
                    e.marks = @splat(0);
                    e.previous = null;
                    e.dot = 0;
                    e.changed = false;
                    last = 0;
                }
                if (op == 'w' or op == 'W') {
                    try e.writeFile(path, first, last, op == 'W');
                    if (quit_mode != 0) try e.quit(quit_mode == 'Q');
                } else try e.readFile(path, last);
                return;
            },
            'q', 'Q' => return e.quit(op == 'Q'),
            '!' => {
                try e.out.flush();
                _ = try @import("rc.zig").run(e.io, e.gpa, e.env, &.{ "-c", try e.a.dupeSentinel(u8, shellText(s), 0) }, e.stdout);
                if (e.verbose) {
                    e.list_column = 0;
                    try e.out.writeAll("!\n");
                }
                return;
            },
            else => return error.Syntax,
        }
        if (s.len == 1 and std.mem.findScalar(u8, "pln", s[0]) != null) suffix = s[0] else if (s.len != 0) return error.Syntax;
        if (suffix != 0) try e.print(e.dot, e.dot, suffix);
    }

    fn quit(e: *Editor, force: bool) !void {
        if (!force and e.verbose and e.changed and e.lines.items.len != 0) {
            e.changed = false;
            return error.Modified;
        }
        e.quitting = true;
    }

    fn execute(e: *Editor, input: *Io.Reader) !void {
        defer if (e.re) |*r| r.deinit();
        while (!e.quitting) {
            try e.out.flush();
            const s = try e.readLine(input) orelse {
                if (e.verbose and e.changed and e.lines.items.len > 0) try e.out.writeAll("?\n");
                break;
            };
            e.command(s, input, false) catch |err| {
                if (err == error.WriteFailed or err == error.OutOfMemory) return err;
                try e.reportError();
                // The original error handler seeks stdin to its end. This
                // terminates command files but leaves interactive pipes open.
                if (e.seekable) {
                    if (e.verbose and e.changed and e.lines.items.len > 0) try e.out.writeAll("?\n");
                    break;
                }
            };
        }
        try e.out.flush();
    }
};

pub fn run(io: Io, gpa: Allocator, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var args = argv;
    var errbuf: [8192]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &errbuf);
    var e = Editor{ .io = io, .a = arena.allocator(), .gpa = gpa, .env = env, .out = out, .stdout = out };
    // ARGBEGIN accepts grouped options. Only o has a switch case,
    // so all other flags are consumed silently. A lone dash ends
    // option processing and is handled separately as quiet mode.
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.findScalar(u8, arg[1..], 'o') != null) {
            e.verbose = false;
            e.out = &stderr.interface;
            e.saved = "/dev/stdout";
        }
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "-")) {
        e.verbose = false;
        args = args[1..];
    }
    // ! commands inherit stdin. Do not prefetch the child's input.
    var buf: [1]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    e.seekable = if (Io.File.stdin().stat(io)) |st| st.kind == .file else |_| false;
    if (e.out != out or args.len > 0) {
        if (e.out == out) e.saved = args[0][0..@min(args[0].len, 127)];
        e.command(if (e.out != out) "a" else "r", &input.interface, false) catch |err| {
            if (err == error.WriteFailed or err == error.OutOfMemory) return err;
            try e.reportError();
            if (e.seekable) input.interface = Io.Reader.fixed("");
        };
    }
    try e.execute(&input.interface);
    return 0;
}

test "ed shell command limits apply before encoding the next rune" {
    const prefix: [505]u8 = @splat('a');
    try std.testing.expectEqualStrings(prefix ++ "界", shellText(prefix ++ "界tail"));
    try std.testing.expectEqualStrings(prefix ++ "b", shellText(prefix ++ "b界tail"));
    try std.testing.expectEqualStrings("echo yes", shellText("echo yes\x00;echo no"));
}

test "ed global edits preserve marks and support undo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    const env = Env.init(std.testing.allocator);
    var e = Editor{ .io = std.testing.io, .a = arena.allocator(), .gpa = std.testing.allocator, .env = &env, .out = &w.writer, .stdout = &w.writer };
    var r = Io.Reader.fixed("a\nred\nblue\nred\n.\n1ka\ng/red/s/r/R/\n,p\nu\n'ap\nQ\n");
    try e.execute(&r);
    try std.testing.expectEqualStrings("Red\nblue\nRed\nRed\n", w.written());
}

test "ed global scripts feed multiline substitutions and appended input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    const env = Env.init(std.testing.allocator);
    var e = Editor{ .io = std.testing.io, .a = arena.allocator(), .gpa = std.testing.allocator, .env = &env, .out = &w.writer, .stdout = &w.writer };
    var r = Io.Reader.fixed("a\na\nb\na\n.\ng/a/s/a/X\\\nY/\\\na\\\nZ\n,p\nQ\n");
    try e.execute(&r);
    try std.testing.expectEqualStrings("X\nY\nZ\nb\nX\nY\nZ\n", w.written());
}

test "ed subsequent substitutions use the edited line and count skipped empty matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    const env = Env.init(std.testing.allocator);
    var e = Editor{ .io = std.testing.io, .a = arena.allocator(), .gpa = std.testing.allocator, .env = &env, .out = &w.writer, .stdout = &w.writer };
    var r = Io.Reader.fixed("a\naabc\n.\ns/^a//g\ns3/^/X/\ns/^(.)/\\1\\\n/g\n,p\nQ\n");
    try e.execute(&r);
    try std.testing.expectEqualStrings("X\nb\nc\n\n", w.written());
}
