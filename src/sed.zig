const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const regexp = @import("regexp.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);
const line_size = 8192;

fn runeCount(value: Str) usize {
    return std.unicode.utf8CountCodepoints(value) catch value.len;
}

const Address = union(enum) {
    none,
    last,
    line: usize,
    expression: *regexp.EditorMatcher,

    fn matches(ad: Address, e: *Editor) !bool {
        return switch (ad) {
            .none => true,
            .last => e.input.last,
            .line => |n| e.input.number == n,
            .expression => |re| try re.find(e.pattern.bytes.items, 0) != null,
        };
    }
};

const Command = struct {
    op: u8,
    from: Address = .none,
    to: Address = .none,
    active: bool = false,
    first: bool = false,
    negate: bool = false,
    value: Str = "",
    target: usize = 0,
    re: ?*regexp.EditorMatcher = null,
    global: bool = false,
    print: u8 = 0,
    file: ?*Io.File.Writer = null,
    write_stdout: bool = false,
    map: std.AutoHashMapUnmanaged(u21, u21) = .empty,

    fn selected(c: *Command, e: *Editor) !bool {
        c.first = false;
        if (c.active) {
            if (c.to == .line and e.input.number > c.to.line) {
                c.active = false;
                return c.negate;
            }
            if (try c.to.matches(e)) c.active = false;
            return !c.negate;
        }
        if (!try c.from.matches(e)) return c.negate;
        c.first = c.from == .line or c.from == .expression;
        c.active = c.first and c.to != .none;
        return !c.negate;
    }
};

const Program = struct {
    io: Io,
    a: Allocator,
    gpa: Allocator,
    quiet: bool = false,
    flush: bool = false,
    global: bool = false,
    code: std.ArrayList(Command) = .empty,
    regexes: std.ArrayList(*regexp.EditorMatcher) = .empty,
    files: std.StringHashMapUnmanaged(*Io.File.Writer) = .empty,
    labels: std.StringHashMapUnmanaged(?usize) = .empty,
    blocks: std.ArrayList(usize) = .empty,
    text_left: usize = 10000,
    rest: Str = "",
    line: Str = "",

    fn deinit(p: *Program) void {
        for (p.regexes.items) |re| re.deinit();
        var it = p.files.valueIterator();
        while (it.next()) |writer| writer.*.file.close(p.io);
    }

    fn take(p: *Program, c: u8) bool {
        if (p.rest.len == 0 or p.rest[0] != c) return false;
        p.rest = p.rest[1..];
        return true;
    }

    fn space(p: *Program) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
    }

    fn next(p: *Program) !u8 {
        if (p.rest.len == 0) return error.Syntax;
        const c = p.rest[0];
        p.rest = p.rest[1..];
        return c;
    }

    fn delimiter(p: *Program) !Str {
        const rune = utf.decode(p.rest) orelse return error.NoPreviousExpression;
        const delim = p.rest[0..rune.width];
        p.rest = p.rest[rune.width..];
        return delim;
    }

    fn string(p: *Program, delim: Str, escapes: bool) !Str {
        var buf: Bytes = .empty;
        if (delim[0] == '\n') p.space();
        while (p.rest.len > 0) {
            if (std.mem.startsWith(u8, p.rest, delim)) {
                p.rest = p.rest[delim.len..];
                return buf.items;
            }
            var c = try p.next();
            if (c == '\n') return error.Syntax;
            if (c == '\\') {
                if (p.rest.len == 0 and delim[0] == '\n') break;
                c = try p.next();
                if (delim[0] != '\n' and c == 'n') c = '\n' else if (escapes) try buf.append(p.a, '\\');
                if (delim[0] == '\n' and c == '\n') p.space();
            }
            try buf.append(p.a, c);
        }
        if (delim[0] != '\n') return error.Syntax;
        return buf.items;
    }

    fn expression(p: *Program, delim: Str) !*regexp.EditorMatcher {
        const before = p.rest.len;
        const pattern = p.string(delim, true) catch |err| return if (err == error.Syntax) error.TooMuchText else err;
        // compile uses a 512-byte UTF-8 buffer. It retains the backslash
        // of a newline escape, so count the original pattern bytes.
        if (before - p.rest.len - delim.len > 512) return error.TooMuchText;
        if (pattern.len == 0) return p.regexes.getLastOrNull() orelse error.NoPreviousExpression;
        const re = try p.a.create(regexp.EditorMatcher);
        re.* = try regexp.EditorMatcher.init(p.gpa, pattern, .{ .libregexp = true });
        errdefer re.deinit();
        try p.regexes.append(p.a, re);
        return re;
    }

    fn address(p: *Program) !Address {
        if (p.take('$')) return .last;
        if (p.take('/')) return .{ .expression = p.expression("/") catch |err| {
            return if (err == error.NoPreviousExpression) error.NoAddressExpression else err;
        } };
        if (p.rest.len == 0 or !std.ascii.isDigit(p.rest[0])) return .none;
        var n: usize = 0;
        while (p.rest.len > 0 and std.ascii.isDigit(p.rest[0])) n = n *| 10 +| ((try p.next()) - '0');
        if (n == 0) return error.InvalidAddress;
        return .{ .line = n };
    }

    fn label(p: *Program, definition: bool) !Str {
        p.rest = std.mem.trimStart(u8, p.rest, " ");
        const n = if (definition) std.mem.findAny(u8, p.rest, "; \t#") orelse p.rest.len else p.rest.len;
        const name = p.rest[0..n];
        if (runeCount(name) > 7) return error.LabelTooLong;
        p.rest = p.rest[n..];
        // Branches reserve entries before their definitions. Slot zero
        // belongs to the implicit end-of-script target.
        if (name.len == 0 and !definition) return name;
        const entry = try p.labels.getOrPut(p.a, name);
        if (!entry.found_existing) {
            if (p.labels.count() > 48 + @as(usize, @intFromBool(p.labels.contains("")))) return error.TooManyLabels;
            entry.value_ptr.* = null;
        }
        if (definition) {
            if (entry.value_ptr.* != null) return error.DuplicateLabel;
            entry.value_ptr.* = p.code.items.len;
            if (p.rest.len != 0 and p.rest[0] != ';' and p.rest[0] != '#') return error.Syntax;
        }
        return name;
    }

    fn yRune(source: *Str) !u21 {
        const r = utf.decode(source.*) orelse return error.Syntax;
        source.* = source.*[r.width..];
        if (r.value == '\\' and source.len != 0 and source.*[0] == 'n') {
            source.* = source.*[1..];
            return '\n';
        }
        return r.value;
    }

    fn transliteration(p: *Program, cmd: *Command) !void {
        if (p.rest.len == 0) return;
        const delim = try p.delimiter();
        var left = p.rest;
        // ycomp skips quoted runes when locating the second alphabet.
        // During translation only \n is special. Other backslashes
        // occupy a position of their own in either alphabet.
        while (!std.mem.startsWith(u8, p.rest, delim)) {
            _ = p.take('\\');
            const r = utf.decode(p.rest) orelse return error.Syntax;
            if (r.value == '\n') return error.Syntax;
            p.rest = p.rest[r.width..];
        }
        p.rest = p.rest[delim.len..];
        while (!std.mem.startsWith(u8, left, delim)) {
            if (std.mem.startsWith(u8, p.rest, delim)) return error.Syntax;
            const from = try yRune(&left);
            const to = try yRune(&p.rest);
            try cmd.map.put(p.a, from, to);
        }
        if (!std.mem.startsWith(u8, p.rest, delim)) return error.Syntax;
        p.rest = p.rest[delim.len..];
    }

    // fcomp shares addspace across all -e and -f scripts. Each compiled
    // string includes a terminating rune, and an escaped substitution
    // character takes two slots (escape marker and literal).
    fn text(p: *Program, delim: Str, replacement: bool) !Str {
        const source = p.rest;
        const value = try p.string(delim, replacement);
        const stored = if (replacement) source[0..source.len - p.rest.len -| delim.len] else value;
        const need = runeCount(stored) + 1;
        if (need > p.text_left) return if (replacement) error.Syntax else error.TooMuchText;
        p.text_left -= need;
        return value;
    }

    fn outputFile(p: *Program, cmd: *Command) !void {
        if (!p.take(' ')) return error.Syntax;
        const name = try p.string("\n", false);
        // Output slot zero belongs to stdout and has an empty name.
        if (name.len == 0) {
            cmd.write_stdout = true;
            return;
        }
        if (p.files.get(name)) |file| {
            cmd.file = file;
            return;
        }
        if (p.files.count() >= 119) {
            if (cmd.op == 's') {
                std.debug.print("sed: Too many files in w commands 1\n", .{});
            } else {
                std.debug.print("sed: Too many files in w commands 2 \nnfiles = 120; MAXF = 120\n", .{});
            }
            return error.CannotCreate;
        }
        // open_file seeks once, then reuses a buffered writer for every
        // command with this name. A failed script must preserve old bytes.
        const file = Io.Dir.cwd().createFile(p.io, name, .{ .truncate = false }) catch {
            std.debug.print("sed: Cannot create {s}\n", .{name});
            return error.CannotCreate;
        };
        errdefer file.close(p.io);
        const writer = try p.a.create(Io.File.Writer);
        writer.* = file.writerStreaming(p.io, try p.a.alloc(u8, 8192));
        const size = try file.length(p.io);
        if (size != 0) try writer.seekTo(size);
        try p.files.put(p.a, name, writer);
        cmd.file = writer;
    }

    fn parseFile(p: *Program, path: Str) !void {
        const file = Io.Dir.cwd().openFile(p.io, path, .{}) catch |err| {
            // Bopen accepts a directory and Bgetrune then returns EOF.
            if (err == error.IsDir) return;
            std.debug.print("sed: Cannot open pattern-file: {f}\n\n", .{utf.fmtString(path)});
            return error.CannotOpenScript;
        };
        defer file.close(p.io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(p.io, &buf);
        try p.parse(&reader.interface, true);
    }

    fn parseArg(p: *Program, source: Str) !void {
        var reader = Io.Reader.fixed(source);
        try p.parse(&reader, false);
    }

    fn scriptRune(reader: *Io.Reader, file: bool) ?utf.Rune {
        // Bgetrune waits for a full rune. argv uses chartorune.
        if (file) return utf.read(reader) catch null;
        const r = utf.decode(reader.buffered()) orelse return null;
        reader.toss(r.width);
        return r;
    }

    // rline ends at an unescaped newline. Only command-line scripts
    // receive a synthetic final newline, which may itself be escaped.
    fn parse(p: *Program, reader: *Io.Reader, file: bool) !void {
        while (true) {
            // rline stores through lbend inclusively. Keep consuming
            // escaped newlines even past the buffer or the first NUL.
            var left: usize = line_size + 1;
            var escaped = false;
            var line: Bytes = .empty;
            while (scriptRune(reader, file)) |r| {
                if (!escaped and r.value == '\n') break;
                escaped = !escaped and r.value == '\\';
                if (r.value == 0) left = 0;
                if (left == 0) continue;
                left -= 1;
                var bytes: [4]u8 = undefined;
                const width = utf.runetochar(&bytes, r.value);
                try line.appendSlice(p.a, bytes[0..width]);
            } else {
                if (!file and !escaped) try p.parseLine(line.items);
                return;
            }
            try p.parseLine(line.items);
        }
    }

    fn parseLine(p: *Program, source: Str) !void {
        p.line = source;
        p.rest = source;
        while (true) {
            p.rest = std.mem.trimStart(u8, p.rest, " \t;");
            if (p.rest.len == 0 or p.take('#')) return;
            var cmd = Command{ .op = 0, .from = try p.address() };
            if (cmd.from != .none and (p.take(',') or p.take(';'))) cmd.to = try p.address();
            p.space();
            while (p.take('!')) cmd.negate = true;
            cmd.op = p.next() catch return error.UnrecognizedCommand;
            if (cmd.from != .none and (cmd.op == ':' or cmd.op == '}')) return error.NoAddresses;
            if (cmd.to != .none and std.mem.findScalar(u8, "=airq", cmd.op) != null) return error.OneAddress;
            switch (cmd.op) {
                '{' => try p.blocks.append(p.a, p.code.items.len),
                '}' => {
                    const open = p.blocks.pop() orelse return error.ExtraClosingBrace;
                    p.code.items[open].target = p.code.items.len;
                    continue;
                },
                ':' => {
                    _ = try p.label(true);
                    continue;
                },
                'b', 't' => cmd.value = try p.label(false),
                'c', 'a', 'i' => {
                    _ = p.take('\\');
                    if (!p.take('\n')) return error.Syntax;
                    cmd.value = try p.text("\n", false);
                },
                'r' => {
                    if (!p.take(' ')) return error.Syntax;
                    cmd.value = try p.text("\n", false);
                },
                'w' => try p.outputFile(&cmd),
                's' => {
                    const delim = try p.delimiter();
                    cmd.re = try p.expression(delim);
                    cmd.value = try p.text(delim, true);
                    cmd.global = p.take('g') or p.global;
                    if (p.take('p')) cmd.print = 'p';
                    if (p.take('P')) cmd.print = 'P';
                    if (p.take('w')) try p.outputFile(&cmd);
                },
                'y' => try p.transliteration(&cmd),
                '=', 'd', 'D', 'g', 'G', 'h', 'H', 'l', 'n', 'N', 'p', 'P', 'q', 'x' => {},
                else => return error.UnrecognizedCommand,
            }
            if (cmd.op != '{' and cmd.op != 'a' and cmd.op != 'i' and cmd.op != 'c' and cmd.op != 'r' and !cmd.write_stdout and cmd.file == null and p.rest.len != 0 and p.rest[0] != ';' and p.rest[0] != '\n') return error.Syntax;
            if (p.code.items.len >= 511) return error.TooManyCommands;
            try p.code.append(p.a, cmd);
        }
    }

    fn diagnose(p: *Program, err: anyerror) !u8 {
        const msg: Str = switch (err) {
            error.CannotCreate, error.CannotOpenScript => return 1,
            error.MissingPattern => "missing pattern",
            error.MissingPatternFile => "no pattern-file",
            error.NoAddressExpression => "First RE may not be null",
            error.InvalidAddress => "line number 0 is illegal",
            error.ExtraOpeningBrace => "Too many {'s",
            error.ExtraClosingBrace => "Too many }'s",
            error.NoPreviousExpression => "First RE may not be null.",
            error.OutOfMemory => return err,
            else => "",
        };
        if (msg.len > 0) std.debug.print("sed: {s}\n", .{msg}) else {
            const what: Str = switch (err) {
                error.DuplicateLabel => "Duplicate labels",
                error.TooManyLabels => "Too many labels",
                error.LabelTooLong => "Label too long",
                error.UndefinedLabel => "Undefined label",
                error.NoAddresses => "No addresses allowed",
                error.OneAddress => "Only one address allowed",
                error.UnrecognizedCommand => "Unrecognized command",
                error.TooMuchText => "Too much text",
                error.TooManyCommands => "Too many commands, last",
                else => "Command garbled",
            };
            std.debug.print("sed: {s}: {s}\n", .{ what, p.line });
        }
        return 1;
    }

    fn resolve(p: *Program) !void {
        if (p.blocks.items.len != 0) return error.ExtraOpeningBrace;
        for (p.code.items) |*c| {
            if (c.op == 'b' or c.op == 't') c.target = if (c.value.len == 0) p.code.items.len else p.labels.get(c.value).? orelse {
                p.line = c.value;
                return error.UndefinedLabel;
            };
        }
    }
};

const Input = struct {
    io: Io,
    files: Args,
    stdin: bool,
    reader: ?Io.File.Reader = null,
    pending: ?utf.Rune = null,
    buffer: [8192]u8 = undefined,
    number: usize = 0,
    last: bool = false,

    fn close(in: *Input) void {
        if (in.reader) |*r| {
            if (in.stdin) in.stdin = false else r.file.close(in.io);
            in.reader = null;
        }
    }

    fn next(in: *Input, a: Allocator, buf: *Bytes) !bool {
        while (true) {
            if (in.reader == null) {
                if (!in.stdin and in.files.len == 0) return false;
                const file = if (in.stdin) Io.File.stdin() else Io.Dir.cwd().openFile(in.io, in.files[0], .{}) catch |err| {
                    if (err == error.IsDir) {
                        in.files = in.files[1..];
                        continue;
                    }
                    std.debug.print("sed: Can't open {f}\n", .{utf.fmtString(in.files[0])});
                    return error.CannotOpenInput;
                };
                if (!in.stdin) in.files = in.files[1..];
                in.reader = file.readerStreaming(in.io, &in.buffer);
            }
            const r = &in.reader.?.interface;
            const start = buf.items.len;
            // The reference reserves 8192 runes for the pattern space.
            // Consume the rest of an oversized input line without emitting it.
            var left = @as(usize, line_size) -| runeCount(buf.items);
            var terminated = false;
            // gline looks ahead with Bgetrune, so an incomplete final
            // rune or a read error marks the preceding line as last.
            var current = in.pending orelse (utf.read(r) catch null);
            in.pending = null;
            while (current) |c| : (current = utf.read(r) catch null) {
                if (c.value == '\n') {
                    terminated = true;
                    break;
                }
                if (c.value == 0 or left == 0) continue;
                left -= 1;
                var bytes: [4]u8 = undefined;
                const n = try std.unicode.wtf8Encode(c.value, &bytes);
                try buf.appendSlice(a, bytes[0..n]);
            }
            if (terminated) in.pending = utf.read(r) catch null;
            if (in.pending == null) in.close();
            if (!terminated and buf.items.len == start) continue;
            in.number += 1;
            in.last = in.reader == null and in.files.len == 0;
            return true;
        }
    }
};

fn list(w: *Io.Writer, text: Str) !void {
    var rest = text;
    var col: usize = 0;
    while (utf.decode(rest)) |r| {
        rest = rest[r.width..];
        var buf: [8]u8 = undefined;
        const escaped: Str = switch (r.value) {
            8 => "\\b",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            '\\' => "\\\\",
            else => if (r.value >= 32 and r.value < 127) try std.fmt.bufPrint(&buf, "{c}", .{@as(u8, @intCast(r.value))}) else try std.fmt.bufPrint(&buf, "\\x{x:0>4}", .{@as(u16, @truncate(r.value))}),
        };
        for (escaped) |c| {
            try w.writeByte(c);
            col += 1;
            if (col == 73) {
                try w.writeAll("\\\n");
                col = 0;
            }
        }
    }
    if (std.mem.endsWith(u8, text, " ")) try w.writeAll("\\n");
    try w.writeByte('\n');
}

// G and H check the limit after copying each nonzero rune. At the
// boundary spend/hspend points at the final rune, not past it. Commands
// scanning to NUL still see that rune, but putline and the next append
// use the shorter length. Keep the whole rune even when y changes its
// byte width, without relying on storage beyond the reference buffers.
const Space = struct {
    bytes: Bytes = .empty,
    clipped: bool = false,

    fn written(space: Space) Str {
        const text = space.bytes.items;
        if (!space.clipped) return text;
        var end = text.len - 1;
        while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
        return text[0..end];
    }

    fn reset(space: *Space, append: bool, a: Allocator) !void {
        space.bytes.items.len = if (append) space.written().len else 0;
        space.clipped = false;
        if (append) try space.bytes.append(a, '\n');
    }

    fn copy(space: *Space, a: Allocator, text: Str, append: bool) !void {
        try space.reset(append, a);
        var end = text.len;
        if (append) {
            var left = @as(usize, line_size) -| runeCount(space.bytes.items);
            end = 0;
            while (utf.decode(text[end..])) |r| {
                end += r.width;
                if (left <= 1) {
                    space.clipped = true;
                    break;
                }
                left -= 1;
            }
        }
        try space.bytes.appendSlice(a, text[0..end]);
    }
};

const Editor = struct {
    p: *Program,
    input: Input,
    w: *Io.Writer,
    pattern: Space = .{},
    hold: Space = .{},
    queue: std.ArrayList(*Command) = .empty,
    replaced: bool = false,

    fn read(e: *Editor, append: bool) !bool {
        e.replaced = false;
        try e.pattern.reset(append, e.p.gpa);
        return e.input.next(e.p.gpa, &e.pattern.bytes);
    }

    fn line(e: *Editor, s: Str) !void {
        try e.w.writeAll(s);
        try e.w.writeByte('\n');
        if (e.p.flush) try e.w.flush();
    }

    // cpcom passes each rune to Bputc, including for s///P. Only
    // putline uses Bputrune and flushes under -l.
    fn firstLine(e: *Editor, text: Str) !void {
        var rest = text;
        while (utf.decode(rest)) |r| {
            if (r.value == '\n') break;
            try e.w.writeByte(@truncate(r.value));
            rest = rest[r.width..];
        }
        try e.w.writeByte('\n');
    }

    fn drain(e: *Editor) !void {
        for (e.queue.items) |c| {
            if (c.op == 'a') {
                try e.w.print("{s}\n", .{c.value});
            } else {
                const f = Io.Dir.cwd().openFile(e.p.io, c.value, .{}) catch continue;
                defer f.close(e.p.io);
                var buf: [8192]u8 = undefined;
                var r = f.readerStreaming(e.p.io, &buf);
                _ = r.interface.streamRemaining(e.w) catch |err| switch (err) {
                    error.ReadFailed => continue,
                    else => return err,
                };
            }
        }
        e.queue.clearRetainingCapacity();
    }

    fn substitute(e: *Editor, c: *Command) !bool {
        const a = e.p.gpa;
        var result = Io.Writer.Allocating.init(a);
        defer result.deinit();
        var at: usize = 0;
        var start: usize = 0;
        const text = e.pattern.bytes.items;
        var remaining: ?usize = null;
        var written: usize = 0;
        var at_bol = true;
        while (try c.re.?.findAfter(text, start, at_bol)) |m| {
            const span = m.groups[0].?;
            try result.writer.writeAll(text[at..span.start]);
            const begin = result.written().len;
            // sed uses \1 through \9 for subexpressions. \0 is literal.
            var i: usize = 0;
            while (i < c.value.len) : (i += 1) {
                const group: usize = switch (c.value[i]) {
                    '&' => 0,
                    '\\' => blk: {
                        i += 1;
                        if (i == c.value.len) break;
                        if (c.value[i] >= '1' and c.value[i] <= '9') break :blk c.value[i] - '0';
                        try result.writer.writeByte(c.value[i]);
                        continue;
                    },
                    else => {
                        try result.writer.writeByte(c.value[i]);
                        continue;
                    },
                };
                const sub = m.groups[group] orelse {
                    std.debug.print("sed: Invalid back reference \\{d}\n", .{group});
                    return error.InvalidBackreference;
                };
                try result.writer.writeAll(text[sub.start..sub.end]);
            }
            // dosub checks each rune copied into the replacement and
            // suffix on every match. Count the suffix once, then subtract
            // consumed text to avoid rescanning the line for each match.
            const prefix = written + runeCount(text[at..span.start]);
            written = prefix + runeCount(result.written()[begin..]);
            remaining = (remaining orelse runeCount(text)) -| runeCount(text[at..span.end]);
            const length = written + remaining.?;
            const warnings = length -| @max(prefix, line_size - 1);
            for (0..warnings) |_| std.debug.print("sed: Output line too long.\n", .{});
            at = span.end;
            start = at;
            if (!c.global or start == text.len) break;
            if (span.start == span.end) start += utf.decode(text[start..]).?.width;
            if (start == text.len) break;
            // dosub searches the rewritten line. After a zero-length
            // match the skipped rune also belongs to the new prefix.
            at_bol = if (start != at) text[start - 1] == '\n' else written == 0 or result.written()[result.written().len - 1] == '\n';
        }
        if (remaining != null) {
            try result.writer.writeAll(text[at..]);
            try e.pattern.copy(a, result.written(), false);
            e.replaced = true;
        }
        return remaining != null;
    }

    fn execute(e: *Editor) !void {
        const a = e.p.gpa;
        defer e.input.close();
        defer e.pattern.bytes.deinit(a);
        defer e.hold.bytes.deinit(a);
        defer e.queue.deinit(a);
        while (try e.read(false)) {
            var pc: usize = 0;
            var deleted = false;
            var stop = false;
            while (pc < e.p.code.items.len) {
                const c = &e.p.code.items[pc];
                pc += 1;
                if (!try c.selected(e)) {
                    if (c.op == '{') pc = c.target;
                    continue;
                }
                const text = e.pattern.bytes.items;
                switch (c.op) {
                    '{' => {},
                    '=' => try e.w.print("{d}\n", .{e.input.number}),
                    'a', 'r' => {
                        // MAXADDS includes the terminating null entry.
                        if (e.queue.items.len >= 19) {
                            std.debug.print("sed: sed: Too many {s} after line {d}\n\n", .{
                                if (c.op == 'a') "appends" else "reads", e.input.number,
                            });
                            return error.TooManyAdds;
                        }
                        try e.queue.append(a, c);
                    },
                    'b' => pc = c.target,
                    't' => if (e.replaced) {
                        pc = c.target;
                        e.replaced = false;
                    },
                    'c', 'd', 'D' => {
                        if (c.op == 'c' and c.first) try e.w.print("{s}\n", .{c.value});
                        if (c.op == 'D') {
                            if (std.mem.findScalar(u8, text, '\n')) |n| {
                                @memmove(text[0 .. text.len - n - 1], text[n + 1 ..]);
                                e.pattern.bytes.items.len -= n + 1;
                                e.pattern.clipped = false;
                                pc = 0;
                                continue;
                            }
                        }
                        deleted = true;
                        break;
                    },
                    'h', 'H' => try e.hold.copy(a, text, c.op == 'H'),
                    'g', 'G' => try e.pattern.copy(a, e.hold.bytes.items, c.op == 'G'),
                    'x' => {
                        std.mem.swap(Space, &e.pattern, &e.hold);
                        e.pattern.clipped = false;
                        e.hold.clipped = false;
                    },
                    'i' => try e.w.print("{s}\n", .{c.value}),
                    'p' => try e.line(e.pattern.written()),
                    'P' => try e.firstLine(text),
                    'q' => {
                        stop = true;
                        break;
                    },
                    'l' => try list(e.w, text),
                    'N', 'n' => {
                        if (c.op == 'n' and !e.p.quiet) try e.line(e.pattern.written());
                        try e.drain();
                        if (!try e.read(c.op == 'N')) return;
                    },
                    's', 'w' => {
                        if (c.op == 's' and !try e.substitute(c)) continue;
                        // The P flag jumps to cpcom, bypassing the
                        // optional write that follows p.
                        if (c.print == 'P') {
                            try e.firstLine(e.pattern.bytes.items);
                            continue;
                        }
                        if (c.print != 0) try e.line(e.pattern.written());
                        if (c.write_stdout) try e.line(e.pattern.written());
                        if (c.file) |f| {
                            try f.interface.writeAll(e.pattern.written());
                            try f.interface.writeByte('\n');
                            if (e.p.flush) try f.interface.flush();
                        }
                    },
                    'y' => {
                        var out = Io.Writer.Allocating.init(a);
                        defer out.deinit();
                        var rest: Str = text;
                        while (utf.decode(rest)) |r| {
                            try utf.write(&out.writer, c.map.get(r.value) orelse r.value);
                            rest = rest[r.width..];
                        }
                        e.pattern.bytes.clearRetainingCapacity();
                        try e.pattern.bytes.appendSlice(a, out.written());
                    },
                    else => unreachable,
                }
            }
            if (!deleted and !e.p.quiet) try e.line(e.pattern.written());
            try e.drain();
            if (stop) return;
        }
    }
};

pub fn run(io: Io, gpa: Allocator, argv: Args, out: *Io.Writer) !u8 {
    if (argv.len == 0) return 0;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p = Program{ .io = io, .a = a, .gpa = gpa };
    defer p.deinit();
    var args = argv;
    var script = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        var flags: Str = arg[1..];
        while (utf.decode(flags)) |r| {
            flags = flags[r.width..];
            const flag = r.value;
            switch (flag) {
                'g' => p.global = true,
                'n' => p.quiet = true,
                'l' => p.flush = true,
                'e', 'f' => {
                    if (args.len == 0) return p.diagnose(if (flag == 'f') error.MissingPatternFile else error.MissingPattern);
                    const value = if (flags.len != 0) flags else blk: {
                        const v = args[0];
                        args = args[1..];
                        break :blk v;
                    };
                    const result = if (flag == 'f') p.parseFile(value) else p.parseArg(value);
                    result catch |err| return p.diagnose(err);
                    script = true;
                    break;
                },
                else => {
                    // lib9 %c takes the low byte, omitting an incomplete UTF lead.
                    const c: u8 = @truncate(flag);
                    if (c < 128) std.debug.print("sed: Unknown flag: {c}\n", .{c}) else std.debug.print("sed: Unknown flag: \n", .{});
                },
            }
        }
    }
    if (!script) {
        if (args.len == 0) return p.diagnose(error.MissingPattern);
        p.parseArg(args[0]) catch |err| return p.diagnose(err);
        args = args[1..];
    }
    p.resolve() catch |err| return p.diagnose(err);
    var e = Editor{ .p = &p, .input = .{ .io = io, .files = args, .stdin = args.len == 0 }, .w = out };
    const executed = e.execute();
    var writers = p.files.valueIterator();
    while (writers.next()) |writer| try writer.*.interface.flush();
    executed catch |err| switch (err) {
        error.CannotOpenInput, error.TooManyAdds, error.InvalidBackreference => return 1,
        else => return err,
    };
    return 0;
}

test "sed ranges, branches, backreferences and transliteration" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var p = Program{ .io = std.testing.io, .a = arena.allocator(), .gpa = a };
    defer p.deinit();
    try p.parseArg("1,3{ s/(a+)(b)/\\2-\\1/g; t done\nd\n}\n:done\ny/b/B/");
    try p.resolve();
    try std.testing.expectEqual(4, p.code.items[2].target);
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var e = Editor{ .p = &p, .input = .{ .io = p.io, .files = &.{}, .stdin = false }, .w = &w };
    defer e.pattern.bytes.deinit(a);
    try e.pattern.bytes.appendSlice(a, "aab ab");
    try std.testing.expect(try e.substitute(&p.code.items[1]));
    try std.testing.expectEqualStrings("b-aa b-a", e.pattern.bytes.items);
}
