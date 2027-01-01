// HTML output for the shared roff request and macro interpreter.
const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn inches(n: i64) f64 {
    return @as(f64, @floatFromInt(n)) / 720.0;
}
// Install the default handler as a normal macro. Documents may append,
// rename, remove or completely replace it as in htmlroff/html.c.
pub const default_font =
    \\.ihtml f1
    \\.ihtml f
    \\.ihtml f <span style="font-size: \n(.spt">
    \\.if \n(.f==2 .ihtml f1 <i>
    \\.if \n(.f==3 .ihtml f1 <b>
    \\.if \n(.f==4 .ihtml f1 <b><i>
    \\.if \n(.f==5 .ihtml f1 <tt>
    \\.if \n(.f==6 .ihtml f1 <tt><i>
    \\..
    \\
;

const default_map = @embedFile("troff/font/devutf/utfmap");

const GlyphMap = struct {
    // The first six slots in the 200-entry C table are built-ins.
    const Entry = struct { name: Str, rune: u21 };
    entries: [194]Entry = undefined,
    count: usize = 0,

    fn parse(map: Str) GlyphMap {
        var result = GlyphMap{};
        // Brdline ignores an unterminated final record. Each row is
        // split by getfields into at most ten fields, including empties.
        var lines = std.mem.splitScalar(u8, map, '\n');
        while (lines.next()) |line| {
            if (lines.index == null) break;
            var fields = std.mem.splitScalar(u8, line, '\t');
            for (0..5) |_| {
                const glyph = fields.next() orelse break;
                const name = fields.next() orelse break;
                result.entries[result.count] = .{
                    .name = name[0..@min(2, name.len)],
                    .rune = if (utf.decode(glyph)) |c| c.value else 0,
                };
                result.count += 1;
                if (result.count == result.entries.len) return result;
            }
        }
        return result;
    }

    fn special(map: *const GlyphMap, s: Str) u21 {
        // htmlroff/char.c installs these before reading devutf. In
        // particular mi is the minus sign, not the map's micro sign.
        if (eq(s, "em")) return '—';
        if (eq(s, "en")) return '–';
        if (eq(s, "fm")) return '′';
        if (eq(s, "mi")) return '−';
        if (eq(s, "pl")) return '+';
        if (eq(s, "eq")) return '=';
        for (map.entries[0..map.count]) |entry| if (eq(s, entry.name)) return entry.rune;
        return 0xfffd;
    }
};

pub const Renderer = struct {
    const Chunk = union(enum) { source: Str, html: Str };
    const Diversion = struct {
        key: Str,
        parent: *Io.Writer,
        output: Io.Writer.Allocating,
    };
    const Tag = struct { id: Str, start: Str, end: Str };
    const Definition = struct {
        label: Str,
        key: Str,
        stop: Str,
        ignore: bool,
        append: bool,
        body: Io.Writer.Allocating,
    };
    a: std.mem.Allocator,

    out: *Io.Writer,
    unicode: bool = false,
    program: Str = "htmlroff",
    map: ?*GlyphMap = null,
    source: struct { path: Str = "stdin", line: i64 = 1, depth: u8 = 0 } = .{},

    paragraph: bool = false,
    paragraphs: i64 = 1,
    margins: i64 = 1,
    adjust: i64 = 1,
    prior_spacing: i64 = 120,
    prior_offset: i64 = 720,
    prior_length: i64 = 0,
    line_started: bool = false,
    tab_column: u2 = 0, // runinput advances tabs to the next multiple of four runes.
    continued: bool = false,
    input_depth: u8 = 0,
    definition: ?Definition = null,
    fragment: Str = "",
    at_eof: bool = false,
    decisions: [20]bool = undefined,
    decision_count: usize = 0,
    skip_depth: usize = 0,
    skip_next: bool = false,
    failed: bool = false,
    diversions: [20]Diversion = undefined,
    diversion_depth: usize = 0,
    formatted: std.StringHashMapUnmanaged(std.ArrayList(Chunk)) = .empty,
    dot: Str = ".",
    tick: Str = "'",
    escape: Str = "\\",
    output_trap: ?Str = null,
    requests: std.StringHashMapUnmanaged(Str) = .empty,
    tags: std.ArrayList(Tag) = .empty,
    blocks: std.ArrayList(Tag) = .empty,
    offset: i64 = 0,
    fonts: [10]Str = .{ "", "R", "I", "B", "BI", "CW", "", "", "", "" },
    font_number: i64 = 0,
    prior_font: i64 = 0,
    face: usize = 1,
    size: i64 = 10,
    fn lookup(r: *Renderer, f: anytype, name: Str) !u21 {
        var rune: u21 = 0xfffd;
        if (name.len == 2 and std.ascii.isAscii(name[0]) and std.ascii.isAscii(name[1])) {
            if (r.map == null) {
                const path = try std.fs.path.join(f.d.a, &.{ f.root, "troff/font/devutf/utfmap" });
                const data = Io.Dir.cwd().readFileAlloc(f.io, path, f.d.a, .unlimited) catch |err| switch (err) {
                    error.FileNotFound => default_map,
                    else => return err,
                };
                const map = try f.d.a.create(GlyphMap);
                map.* = GlyphMap.parse(data);
                if (map.count == map.entries.len) std.debug.print("{s}: trtab too small\n", .{r.program});
                r.map = map;
            }
            rune = r.map.?.special(name);
        }
        if (rune == 0xfffd) std.debug.print("htmlroff: {s}:{d}: unknown char {s}({s}\n", .{ r.source.path, r.source.line, r.escape, name });
        return rune;
    }

    // .html and .ihtml pass through literal markup delimiters. Other
    // characters still use htmlroff's entity and quote conversion.
    fn markup(r: *Renderer, input: Str) !void {
        var s = input;
        while (utf.decode(s)) |c| {
            s = s[c.width..];
            switch (c.value) {
                39, 96 => try r.literal(c.value, true),
                0...38, 40...95, 97...127 => try r.out.writeByte(@intCast(c.value)),
                else => try r.put(c.value),
            }
        }
    }
    // html.c's closingtag treats end tags and self-closing tags as
    // pops, without matching names or applying HTML void element rules.
    fn closing(r: *Renderer, input: Str) !Str {
        var names: std.ArrayList(Str) = .empty;
        defer names.deinit(r.a);
        var s = input;
        while (std.mem.findScalar(u8, s, '<')) |at| {
            s = s[at + 1 ..];
            const end = std.mem.findScalar(u8, s, '>') orelse s.len;
            if (s.len != 0 and s[0] == '/') {
                _ = names.pop();
            } else if (end == 0 or s[end - 1] != '/') {
                const n = std.mem.findAny(u8, s[0..end], " \t\r\n") orelse end;
                try names.append(r.a, s[0..n]);
            }
            if (end == s.len) break;
            s = s[end + 1 ..];
        }
        var result = Io.Writer.Allocating.init(r.a);
        while (names.pop()) |name| try result.writer.print("</{s}>", .{name});
        return result.written();
    }
    pub fn request(r: *Renderer, is_inline: bool, id: Str, line: Str) !void {
        if (is_inline) {
            try r.setTag(id, line, try r.closing(line));
            return;
        }
        try r.close();
        var n = r.blocks.items.len;
        while (n > 0) {
            n -= 1;
            if (eq(r.blocks.items[n].id, id)) {
                try r.closeBlocks(n);
                break;
            }
        }
        if (line.len == 0) return;
        try r.markup(line);
        try r.out.writeByte('\n');
        const end = try r.closing(line);
        if (end.len == 0) return;
        if (eq(id, "-")) {
            try r.markup(end);
            try r.out.writeByte('\n');
        } else try r.blocks.append(r.a, .{ .id = id, .start = line, .end = end });
    }
    pub fn closeBlocks(r: *Renderer, from: usize) !void {
        while (r.blocks.items.len > from) {
            try r.markup(r.blocks.pop().?.end);
            try r.out.writeByte('\n');
        }
    }
    fn show(r: *Renderer, from: usize) !void {
        if (!r.paragraph) return;
        for (r.tags.items[from..]) |tag| try r.markup(tag.start);
    }
    fn hide(r: *Renderer, from: usize) !void {
        if (!r.paragraph) return;
        var i = r.tags.items.len;
        while (i > from) {
            i -= 1;
            try r.markup(r.tags.items[i].end);
        }
    }
    // html.c's ihtml closes and reopens any inner tags when an
    // enclosing tag changes, preserving the order of the active styles.
    fn setTag(r: *Renderer, id: Str, start: Str, end: Str) !void {
        for (r.tags.items, 0..) |tag, i| {
            if (!eq(tag.id, id)) continue;
            if (eq(tag.start, start)) return;
            try r.hide(i);
            _ = r.tags.orderedRemove(i);
            try r.show(i);
            break;
        }
        if (start.len == 0) return;
        try r.tags.append(r.a, .{ .id = id, .start = start, .end = end });
        if (r.paragraph) try r.markup(start);
    }
    fn setOffset(r: *Renderer, offset: i64) !void {
        r.offset = offset;
        if (offset < 0) return r.setTag(".dv", "<sup>", "</sup>");
        if (offset > 0) return r.setTag(".dv", "<sub>", "</sub>");
        try r.setTag(".dv", "", "");
    }
    fn style(r: *Renderer, f: anytype) !void {
        if (r.face != f.style.face or r.size != f.style.size) try r.changeFont(f);
        try r.open(f);
    }
    fn changeFont(r: *Renderer, f: anytype) !void {
        r.face = f.style.face;
        r.size = f.style.size;
        try r.runMacro(f, "font", false);
    }
    fn runMacro(r: *Renderer, f: anytype, key: Str, before_newline: bool) !void {
        const body = f.macros.get(key) orelse return;
        // runmacro1 restores the enclosing line's beginning-of-line flag.
        const started = r.line_started;
        const continued = r.continued;
        r.continued = false;
        defer {
            r.line_started = started;
            r.continued = continued;
        }
        // The shared interpreter normally enters a macro after the
        // caller's newline. Output traps interrupt the current line.
        const interrupted = before_newline and r.input_depth == r.source.depth;
        if (interrupted) r.source.line -|= 1;
        defer if (interrupted) {
            r.source.line +|= 1;
        };
        try f.invoke(body, "", r.input_depth);
    }
    pub fn takeName(s: *Str) Str {
        if (s.len == 0) return "";
        const bracket = s.*[0] == '[';
        const count: usize = if (bracket) 99 else if (s.*[0] == '(') 2 else 1;
        if (count > 1) s.* = s.*[1..];
        const start = s.*;
        for (0..count) |_| {
            const ch = utf.decode(s.*) orelse return "";
            s.* = s.*[ch.width..];
            if (bracket and ch.value == ']') return start[0 .. start.len - s.len - 1];
        }
        return if (bracket) "" else start[0 .. start.len - s.len];
    }

    pub fn fontRegister(r: *Renderer, f: anytype, key: Str) ?i64 {
        if (eq(key, ".f")) return r.font_number;
        if (eq(key, ".f0")) return r.prior_font;
        if (eq(key, ".s")) return f.style.size;
        if (eq(key, ".s0")) return f.prev.size;
        return null;
    }

    fn selectFont(r: *Renderer, f: anytype, label: Str, line: i64) !void {
        var n: i64 = 0;
        if (label.len != 0 and !eq(label, "P")) {
            if (std.ascii.isDigit(label[0])) {
                n = f.value(label, 'u');
                if (n < 0 or n >= r.fonts.len) {
                    std.debug.print("htmlroff: {s}:{d}: unknown font {d}\n", .{ r.source.path, line, n });
                    n = 1;
                }
            } else {
                for (r.fonts, 0..) |label_at, i| {
                    if (eq(label_at, label)) {
                        n = @intCast(i);
                        break;
                    }
                } else {
                    std.debug.print("htmlroff: {s}:{d}: unknown font {s}\n", .{ r.source.path, line, label });
                    n = 1;
                }
            }
        }
        if (n == 0) n = r.prior_font;
        r.prior_font = r.font_number;
        r.font_number = n;
        // The initial register is zero, rendered using the Roman face.
        f.style.face = @intCast(@max(1, n));
        try r.changeFont(f);
    }
    fn pointSize(r: *Renderer, f: anytype, n: i64) !void {
        const old = f.style.size;
        f.style.size = if (n == 0) f.prev.size else n;
        f.prev.size = old;
        try r.changeFont(f);
    }
    // t2.c accepts one signed digit or a parenthesized pair. Unsigned
    // sizes starting with 1, 2 or 3 also consume a second rune.
    fn inlineSize(r: *Renderer, f: anytype, s: *Str) !bool {
        const start = s.*;
        const relative = s.len > 0 and (s.*[0] == '+' or s.*[0] == '-');
        if (relative) s.* = s.*[1..];
        const pair = s.len > 0 and s.*[0] == '(';
        if (pair) s.* = s.*[1..];
        const first = utf.decode(s.*);
        const digit = if (first) |c| c.value else '\n';
        const valid = digit >= '0' and digit <= '9';
        if (!relative and !valid) {
            const bad = if (first) |c| s.*[0..c.width] else "\n";
            std.debug.print("htmlroff: {s}:{d}: bad size {s}s{s}\n", .{ r.source.path, r.source.line +| @as(i64, @intFromBool(first == null)), r.escape, bad });
            return false;
        }
        if (first) |c| s.* = s.*[c.width..];
        var n = @as(i64, digit) - '0';
        var joined = first == null;
        var malformed = !valid;
        if (pair or (!relative and digit >= '1' and digit <= '3')) {
            const second = utf.decode(s.*);
            const next = if (second) |c| c.value else '\n';
            if (second) |c| s.* = s.*[c.width..] else joined = true;
            if (relative and (next < '0' or next > '9')) malformed = true;
            n = n * 10 + next - '0';
        }
        if (malformed) {
            std.debug.print("htmlroff: {s}:{d}: bad size {s}s{s}{s}\n", .{ r.source.path, r.source.line +| @as(i64, @intFromBool(joined)), r.escape, start[0 .. start.len - s.len], if (joined) "\n" else "" });
        } else {
            if (relative) n = f.style.size +| (if (start[0] == '-') -n else n);
            try r.pointSize(f, n);
        }
        return joined;
    }
    fn fontEscape(r: *Renderer, f: anytype, c: u8, s: *Str) !bool {
        if (c == 's') return r.inlineSize(f, s);
        if (s.len == 0) std.debug.print("htmlroff: {s}:{d}: newline in name\n\n", .{ r.source.path, r.source.line +| 1 });
        try r.selectFont(f, takeName(s), r.source.line);
        return false;
    }
    fn fontArgument(r: *Renderer, f: anytype, c: u8, s: *Str) !bool {
        if (!std.mem.startsWith(u8, s.*, r.escape) or s.len <= r.escape.len or s.*[r.escape.len] != 'n') return r.fontEscape(f, c, s);
        s.* = s.*[r.escape.len + 1 ..];
        const key = takeName(s);
        const value = r.fontRegister(f, key) orelse return false;
        const reg = f.regs.get(key) orelse @import("troff/register.zig"){};
        // getnext can take the second digit from the following input.
        // Keep just one rune of lookahead alongside the register text.
        var buffer: [48]u8 = undefined;
        var writer = Io.Writer.fixed(&buffer);
        try reg.write(&writer, value);
        const extra = if (utf.decode(s.*)) |rune| rune.width else 0;
        try writer.writeAll(s.*[0..extra]);
        var arg: Str = writer.buffered();
        if (try r.fontEscape(f, c, &arg)) return true;
        if (arg.len > extra) {
            try r.style(f);
            try r.out.writeAll(arg[0 .. arg.len - extra]);
        } else s.* = s.*[extra - arg.len ..];
        return false;
    }
    pub fn register(r: *Renderer, key: Str) ?*i64 {
        if (eq(key, ".paragraph")) return &r.paragraphs;
        if (eq(key, ".margin")) return &r.margins;
        if (eq(key, ".j")) return &r.adjust;
        return null;
    }
    // Regular and raw requests have disjoint names in htmlroff. Both
    // take precedence over strings and can be moved or removed by name.
    pub fn initRequests(r: *Renderer) !void {
        const names = "ad af am bd bp br c2 cc ce cf ch cs da de di dt ec em eo ev ex fi fl fp ft " ++
            "hc hw hy ig in it lf lg ll ls lt margin mc mk na ne nf nh nm nn nr ns nx os pc pl pm " ++
            "pn pnr po ps rd rm rn rr rs rt so sp ss sv ti tl tr ul vs wh " ++
            "ab as ds el html ie if ihtml inputpipe pi sy tm";
        var words = std.mem.tokenizeScalar(u8, names, ' ');
        while (words.next()) |word| try r.requests.put(r.a, word, word);
    }
    pub fn rename(r: *Renderer, from: Str, to: Str) !void {
        _ = r.requests.remove(to);
        _ = r.formatted.remove(to);
        if (r.formatted.fetchRemove(from)) |old| try r.formatted.put(r.a, to, old.value);
        if (r.requests.fetchRemove(from)) |old| try r.requests.put(r.a, to, old.value);
    }
    pub fn resolve(r: *Renderer, label: Str) Str {
        const cmd = r.requests.get(label) orelse return "";
        // Several handlers select their operation by the spelling at
        // the call site, even when .rn changed the original name.
        if (eq(cmd, "html") or eq(cmd, "ihtml")) return if (label[0] == 'i') "ihtml" else "html";
        if (eq(cmd, "ds") or eq(cmd, "as")) return if (label[0] == 'd') "ds" else "as";
        if (eq(cmd, "if") or eq(cmd, "ie")) return if (eq(label, "ie")) "ie" else "if";
        if (eq(cmd, "de") or eq(cmd, "am") or eq(cmd, "ig")) return if (eq(label, "am") or eq(label, "ig")) label else "de";
        return cmd;
    }
    fn definitionArg(args: *Str) Str {
        const remaining = std.mem.trimStart(u8, args.*, " \t");
        if (remaining.len == 0) return "";
        if (remaining[0] == '"') {
            var end = if (std.mem.findScalar(u8, remaining[1..], '"')) |n| n + 1 else remaining.len;
            if (end > 1 and end + 1 < remaining.len and remaining[end + 1] == '"') end += 1;
            args.* = remaining[@min(end + 1, remaining.len)..];
            return remaining[1..end];
        }
        const end = std.mem.findAny(u8, remaining, " \t") orelse remaining.len;
        args.* = remaining[end..];
        return remaining[0..end];
    }
    pub fn beginDefinition(r: *Renderer, f: anytype, label: Str, cmd: Str, rest: Str) !void {
        var args = try f.expandLine(rest, 0, true, false);
        const key = definitionArg(&args);
        const stop = if (std.mem.trimStart(u8, args, " \t").len == 0) ".." else definitionArg(&args);
        _ = r.requests.remove(key);
        r.definition = .{
            .label = label,
            .key = key,
            .stop = stop,
            .ignore = eq(cmd, "ig"),
            .append = eq(cmd, "am"),
            .body = Io.Writer.Allocating.init(r.a),
        };
        if (eq(cmd, "am")) try r.definition.?.body.writer.writeAll(f.macros.get(key) orelse "");
    }
    // readline(CopyMode) can consume input from the calling macro or
    // file. Only complete records participate in terminator matching.
    pub fn definitionLine(r: *Renderer, f: anytype, raw: Str, terminated: bool) !void {
        if (!terminated) {
            r.fragment = raw;
            return;
        }
        if (r.escape.len != 0 and std.mem.endsWith(u8, raw, r.escape)) {
            var tail = raw;
            var joined = false;
            while (std.mem.endsWith(u8, tail, r.escape)) {
                tail = tail[0 .. tail.len - r.escape.len];
                joined = !joined;
            }
            if (joined) {
                r.fragment = raw[0 .. raw.len - r.escape.len];
                return;
            }
        }
        const def = &r.definition.?;
        const line = try f.expandLine(std.mem.trimStart(u8, raw, " \t"), 0, true, false);
        if (std.mem.startsWith(u8, line, def.stop)) {
            const tail = line[def.stop.len..];
            if (tail.len == 0 or tail[0] == ' ' or tail[0] == '\t' or std.mem.startsWith(u8, tail, "\\}")) {
                return r.finishDefinition(f, false);
            }
        }
        if (!def.ignore) try def.body.writer.print("{s}\n", .{line});
    }
    pub fn finishDefinition(r: *Renderer, f: anytype, eof: bool) !void {
        var def = r.definition orelse return;
        r.definition = null;
        r.fragment = "";
        if (eof) {
            const quoted = try std.mem.replaceOwned(u8, r.a, def.stop, "'", "''");
            std.debug.print("htmlroff: <no input>: eof in {s}{s} {s} - looking for '{s}'\n", .{ r.dot, def.label, def.key, quoted });
        }
        if (!def.ignore) {
            _ = f.saved.remove(def.key);
            if (!def.append) _ = r.formatted.remove(def.key);
            try f.macros.put(r.a, def.key, def.body.written());
        }
    }
    // skipbody in htmlroff/t16.c scans raw input. A skipped condition
    // must never expand strings, increment registers or install traps.
    fn skipBody(r: *Renderer, body: Str) void {
        var depth: isize = @intCast(r.skip_depth);
        for (body, 0..) |c, i| {
            if (i == 0 or body[i - 1] != '\\') continue;
            if (c == '{') depth += 1;
            if (c == '}') depth -= 1;
        }
        r.skip_depth = @intCast(@max(0, depth));
    }
    fn evaluate(r: *Renderer, f: anytype, body: *Str) !bool {
        var s = body.*;
        var negate = false;
        while (s.len != 0 and s[0] == '!') {
            s = s[1..];
            negate = !negate;
        }
        defer body.* = std.mem.trimStart(u8, s, " \t");
        if (s.len == 0 or s[0] == ' ') return !negate;
        const first = s[0];
        if (std.ascii.isDigit(first) or std.mem.findScalar(u8, "othne", first) != null or
            (r.escape.len != 0 and std.mem.startsWith(u8, s, r.escape)))
        {
            const end = std.mem.findAny(u8, s, " \t") orelse s.len;
            const token = s[0..end];
            s = s[end..];
            const value = if (first == 'o' or first == 't' or first == 'h') token else try f.expandLine(token, 0, false, false);
            if (value.len == 0) return !negate;
            if (std.ascii.isDigit(value[0])) return (f.value(value, 'u') > 0) != negate;
            // A letter condition consumes its trailing whitespace,
            // including a newline if there was no body on this line.
            if (s.len == 0) r.skip_next = true;
            return (value[0] == 'o' or value[0] == 't' or value[0] == 'h') != negate;
        }
        const delimiter = s[0..utf.decode(s).?.width];
        s = s[delimiter.len..];
        const middle = std.mem.find(u8, s, delimiter) orelse return false;
        const left = s[0..middle];
        s = s[middle + delimiter.len ..];
        const end = std.mem.find(u8, s, delimiter) orelse return false;
        const right = s[0..end];
        s = s[end + delimiter.len ..];
        return eq(try f.expandLine(left, 0, false, false), try f.expandLine(right, 0, false, false)) != negate;
    }
    pub fn conditionalLine(r: *Renderer, f: anytype, raw: Str) !?Str {
        if (r.skip_depth != 0 or r.skip_next) {
            r.skip_next = false;
            r.skipBody(raw);
            return null;
        }
        var line = raw;
        while (true) {
            // Selected blocks are part of the current input stream, so
            // requests immediately after an opening brace still run.
            while (r.escape.len != 0 and std.mem.startsWith(u8, line, r.escape) and line.len > r.escape.len) {
                const c = line[r.escape.len];
                if (c != '{' and c != '}') break;
                line = line[r.escape.len + 1 ..];
                if (eq(line, r.escape)) return null;
            }
            const control = r.controlWidth(line);
            if (control == 0) return line;
            const rest = std.mem.trimStart(u8, line[control..], " \t");
            const end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
            const cmd = r.resolve(rest[0..end]);
            if (!eq(cmd, "if") and !eq(cmd, "ie") and !eq(cmd, "el")) return line;
            line = std.mem.trimStart(u8, rest[end..], " \t");
            var accepted = true;
            if (eq(cmd, "el")) {
                if (r.decision_count == 0) {
                    std.debug.print("htmlroff: {s}:{d}: {s}el underflow\n", .{ r.source.path, r.source.line, r.dot });
                } else {
                    r.decision_count -= 1;
                    accepted = !r.decisions[r.decision_count];
                }
            } else {
                accepted = try r.evaluate(f, &line);
                if (eq(cmd, "ie")) {
                    if (r.decision_count == r.decisions.len) {
                        std.debug.print("{s}: {s}ie overflow\n", .{ r.program, r.dot });
                        r.failed = true;
                        f.stopped = true;
                        return null;
                    }
                    r.decisions[r.decision_count] = accepted;
                    r.decision_count += 1;
                }
            }
            if (r.skip_next) {
                r.skip_next = !accepted;
                return null;
            }
            if (!accepted) {
                r.skipBody(line);
                return null;
            }
        }
    }
    pub fn controlWidth(r: *const Renderer, input: Str) usize {
        if (std.mem.startsWith(u8, input, r.dot)) return r.dot.len;
        if (std.mem.startsWith(u8, input, r.tick)) return r.tick.len;
        return 0;
    }
    fn warn(r: *Renderer, msg: Str, cmd: Str) void {
        if (r.at_eof) return std.debug.print("htmlroff: <no input>: {s} {s}{s}\n", .{ msg, r.dot, cmd });
        std.debug.print("htmlroff: {s}:{d}: {s} {s}{s}\n", .{ r.source.path, r.source.line +| 1, msg, r.dot, cmd });
    }
    // t7.c saves already formatted output in chunks. A nested diversion
    // closes the current chunk and resumes it in a new one on return.
    fn flushDiversion(r: *Renderer, f: anytype) !void {
        if (r.diversion_depth == 0) return;
        const div = &r.diversions[r.diversion_depth - 1];
        const entry = try r.formatted.getOrPut(r.a, div.key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        // In t7.c macros, strings and diversions share one namespace.
        // Keep source appended by .am or .as unevaluated until invocation.
        if (f.macros.fetchRemove(div.key)) |prefix| {
            try entry.value_ptr.append(r.a, .{ .source = prefix.value });
        }
        try entry.value_ptr.append(r.a, .{ .html = div.output.written() });
        div.output = .init(r.a);
    }
    fn divert(r: *Renderer, f: anytype, key: Str, append: bool) !void {
        try r.close();
        try r.flushDiversion(f);
        if (key.len == 0) {
            if (r.diversion_depth != 0) {
                r.diversion_depth -= 1;
                r.out = r.diversions[r.diversion_depth].parent;
            }
            return;
        }
        if (r.diversion_depth == r.diversions.len) {
            std.debug.print("{s}: {s}di overflow\n", .{ r.program, r.dot });
            r.failed = true;
            f.stopped = true;
            return;
        }
        if (!append) {
            _ = r.formatted.remove(key);
            _ = f.macros.remove(key);
        }
        const div = &r.diversions[r.diversion_depth];
        div.* = .{ .key = key, .parent = r.out, .output = .init(r.a) };
        r.diversion_depth += 1;
        r.out = &div.output.writer;
    }
    pub fn replay(r: *Renderer, f: anytype, key: Str, args: Str) anyerror!bool {
        const chunks = r.formatted.get(key) orelse return false;
        const tail = f.macros.get(key);
        for (chunks.items) |chunk| {
            if (f.stopped) break;
            switch (chunk) {
                .source => |source| try f.invoke(source, args, r.input_depth),
                .html => |html| {
                    try r.close();
                    try r.out.writeAll(html);
                    r.continued = false;
                    try r.newline(f, false);
                },
            }
        }
        if (tail) |source| if (!f.stopped) try f.invoke(source, args, r.input_depth);
        return true;
    }
    // htmlroff/t3.c through t6.c use different default units and
    // break rules from the typesetter, including signed indents.
    pub fn layout(r: *Renderer, f: anytype, cmd: Str, label: Str, arg: Str, rest: Str) !bool {
        if (eq(cmd, "di") or eq(cmd, "da")) {
            if (rest.len != 0) r.warn("extra arguments to", label);
            try r.divert(f, arg, label.len < 2 or label[1] != 'i');
        } else if (eq(cmd, "cc") or eq(cmd, "c2") or eq(cmd, "ec")) {
            const default: Str = if (eq(cmd, "cc")) "." else if (eq(cmd, "c2")) "'" else "\\";
            const first = if (utf.decode(arg)) |c| arg[0..c.width] else default;
            if (eq(cmd, "cc")) r.dot = first else if (eq(cmd, "c2")) r.tick = first else r.escape = first;
        } else if (eq(cmd, "eo")) {
            if (arg.len != 0) r.warn("too many arguments for", label);
            r.escape = "";
        } else if (eq(cmd, "ft")) {
            try r.selectFont(f, arg, r.source.line +| 1);
        } else if (eq(cmd, "fp")) {
            if (rest.len == 0) {
                r.warn("missing arguments to", cmd);
            } else {
                const pos = f.value(arg, 'u');
                if (pos <= 0 or pos >= r.fonts.len) {
                    std.debug.print("htmlroff: {s}:{d}: bad font position {d}\n", .{ r.source.path, r.source.line +| 1, pos });
                } else r.fonts[@intCast(pos)] = rest[0 .. std.mem.findAny(u8, rest, " \t") orelse rest.len];
            }
        } else if (eq(cmd, "ps")) {
            try r.pointSize(f, f.relative(arg, 'u', f.style.size));
        } else if (eq(cmd, "ss") or eq(cmd, "cs") or eq(cmd, "bd") or eq(cmd, "mc") or eq(cmd, "nm") or eq(cmd, "nn") or eq(cmd, "tr") or eq(cmd, "tl")) {
            r.warn("ignoring", label);
        } else if (eq(cmd, "wh") or eq(cmd, "ch")) {
            // htmlroff/t7.c has just one output trap, at position zero.
            // Moving to a nonzero position leaves it in place.
            if (arg.len == 0) return true;
            const second = rest[0 .. std.mem.findAny(u8, rest, " \t") orelse rest.len];
            if (eq(cmd, "wh")) {
                if (f.value(arg, 'u') == 0) r.output_trap = if (second.len == 0) null else second;
            } else if (second.len == 0) {
                if (eq(r.output_trap orelse "", arg)) r.output_trap = null;
            } else if (f.value(second, 'u') == 0) r.output_trap = arg;
        } else if (eq(cmd, "dt")) {
            if (r.at_eof) {
                std.debug.print("htmlroff: <no input>: ignoring diversion trap\n", .{});
            } else {
                std.debug.print("htmlroff: {s}:{d}: ignoring diversion trap\n", .{ r.source.path, r.source.line +| 1 });
            }
        } else if (eq(cmd, "em")) {
            if (arg.len == 0) {
                r.warn("not enough arguments for", label);
                return true;
            }
            if (rest.len != 0) r.warn("too many arguments for", label);
            const old = f.macros.get("eof") orelse "";
            try f.macros.put(r.a, "eof", try std.fmt.allocPrint(r.a, "{s}.{s}\n", .{ old, arg }));
        } else if (eq(cmd, "margin") or eq(cmd, "ti")) {
            if (arg.len == 0) {
                r.warn("not enough arguments for", label);
                return true;
            }
            if (rest.len != 0) r.warn("too many arguments for", label);
            if (eq(cmd, "margin")) {
                r.margins = f.value(arg, 'u');
            } else {
                try r.close();
                f.temp = f.value(arg, 'm');
            }
        } else if (eq(cmd, "in")) {
            try r.close();
            const old = f.indent;
            f.indent = if (arg.len == 0) f.prior_indent else f.relative(arg, 'm', old);
            f.prior_indent = old;
            f.temp = null;
            if (std.mem.findAny(u8, rest, " \t") != null) r.warn("extra arguments to", cmd);
        } else if (eq(cmd, "ll")) {
            const old = f.length;
            const n = if (arg.len > 0 and (arg[0] == '+' or arg[0] == '-')) f.relative(arg, 'v', old) else f.value(arg, 'm');
            f.length = if (n == 0) r.prior_length else n;
            r.prior_length = old;
            if (rest.len != 0) r.warn("extra arguments to", cmd);
        } else if (eq(cmd, "po")) {
            const old = f.d.offset;
            f.d.offset = if (arg.len == 0) r.prior_offset else f.relative(arg, 'v', old);
            r.prior_offset = old;
        } else if (eq(cmd, "vs")) {
            const old = f.spacing;
            const n = if (arg.len == 0) 120 else f.relative(arg, 'p', old);
            f.spacing = if (n == 0) r.prior_spacing else n;
            r.prior_spacing = old;
        } else if (eq(cmd, "ls")) {
            const old = f.line_spacing;
            const n = f.value(arg, 'u');
            f.line_spacing = if (n == 0) f.prior_line_spacing else n;
            f.prior_line_spacing = old;
        } else if (eq(cmd, "sp") or eq(cmd, "sv")) {
            if (f.no_space or (arg.len != 0 and arg[0] == '|')) return true;
            const n = if (arg.len == 0) f.spacing else f.value(arg, 'v');
            try r.space(if (n > 5 * 720) f.spacing else n);
        } else if (eq(cmd, "ad")) {
            r.adjust |= 1;
            if (arg.len != 0) r.adjust = switch (arg[0]) {
                'r' => 5,
                'c' => 3,
                'b', 'n' => 1,
                'l' => 0,
                '0'...'5' => arg[0] - '0',
                else => blk: {
                    const first = utf.decode(arg).?;
                    std.debug.print("{s}:{d}: bad adjust {s}\n", .{ r.source.path, r.source.line +| 1, arg[0..first.width] });
                    break :blk r.adjust;
                },
            };
        } else if (eq(cmd, "pl") or eq(cmd, "pn") or eq(cmd, "rt")) {
            r.warn("ignoring", label);
        } else if (eq(cmd, "bp") or eq(cmd, "ne") or eq(cmd, "mk") or eq(cmd, "os")) {
            return true;
        } else if (eq(cmd, "ce")) {
            f.center = if (arg.len == 0) 1 else f.value(arg, 'u');
        } else if (eq(cmd, "na") or eq(cmd, "fi") or eq(cmd, "nf") or eq(cmd, "br") or eq(cmd, "ns") or eq(cmd, "rs")) {
            if (arg.len != 0) r.warn("too many arguments for", label);
            if (eq(cmd, "na")) r.adjust &= ~@as(i64, 1);
            if (eq(cmd, "fi") or eq(cmd, "nf")) f.fill = eq(cmd, "fi");
            if (eq(cmd, "ns") or eq(cmd, "rs")) f.no_space = eq(cmd, "ns");
            if (eq(cmd, "br")) try r.close();
        } else return false;
        return true;
    }
    pub fn close(r: *Renderer) !void {
        if (!r.paragraph) return;
        try r.setOffset(0);
        try r.hide(0);
        if (r.paragraphs != 0) try r.out.writeAll("</p>");
        r.paragraph = false;
    }
    pub fn space(r: *Renderer, n: i64) !void {
        try r.close();
        try r.out.print("<p style=\"margin-top: 0; margin-bottom: {d:.2}in\"></p>\n", .{inches(n)});
    }
    fn open(r: *Renderer, f: anytype) !void {
        if (r.diversion_depth == 0) if (r.output_trap) |key| {
            r.output_trap = null;
            try r.runMacro(f, key, true);
        };
        r.line_started = true;
        if (r.paragraph) return;
        r.paragraph = true;
        if (r.paragraphs == 0) return r.show(0);
        f.no_space = false;
        const alignment: Str = if (f.center != 0) "center" else switch (r.adjust) {
            1 => "justify",
            3 => "center",
            5 => "right",
            else => "left",
        };
        const height = f.spacing *| f.line_spacing;
        try r.out.print("<p style=\"line-height: {d:.1}em; ", .{@as(f64, @floatFromInt(if (height == 0) 120 else height)) / 100.0});
        if (r.margins != 0) try r.out.print("margin-left: {d:.2}in; ", .{inches(f.d.offset +| f.indent)});
        try r.out.print("text-indent: {d:.2}in; ", .{inches(f.temp orelse 0)});
        if (r.margins != 0) try r.out.print("margin-right: {d:.2}in; ", .{inches(@max(0, 5760 -| f.length -| f.d.offset))});
        try r.out.print("margin-top: 0; margin-bottom: 0; text-align: {s};\">\n", .{alignment});
        try r.show(0);
        f.temp = null;
    }
    fn put(r: *Renderer, c: u21) !void {
        switch (c) {
            '&' => return r.out.writeAll("&amp;"),
            '<' => return r.out.writeAll("&lt;"),
            '>' => return r.out.writeAll("&gt;"),
            else => {},
        }
        if (c == '′') {
            try r.out.writeAll("<sup>");
            try r.encoded(c);
            return r.out.writeAll("</sup>");
        }
        try r.encoded(c);
    }
    fn encoded(r: *Renderer, c: u21) !void {
        if (c < 128 or r.unicode) return utf.write(r.out, c);
        for (@import("tcsdata.zig").entities) |entity| if (entity[1] == c and entity[0][0] != '_') return r.out.print("&{s};", .{entity[0]});
        try r.out.print("&#{d};", .{c});
    }
    fn literal(r: *Renderer, value: u21, fill: bool) !void {
        if (value == '\t') {
            const spaces = 4 - @as(usize, r.tab_column);
            r.tab_column = 0;
            for (0..spaces) |_| try r.put(if (fill) ' ' else 160);
            return;
        }
        r.tab_column +%= 1;
        if (value == 39) {
            try r.out.writeAll("&rsquo;");
        } else if (value == 96) {
            try r.out.writeAll("&lsquo;");
        } else if (!fill and value == ' ') try r.put(160) else try r.put(value);
    }

    // Like getqarg in htmlroff/t2.c, stop at MaxLine-1 runes or
    // a closing quote. A newline inside the argument is a literal rune.
    const Argument = struct {
        bytes: Str = "",
        count: usize = 0,
        malformed: bool = false,
        eof: bool = false,
        joined: bool = false,
    };
    fn delimited(r: *Renderer, f: anytype, rest: *Str, lines: anytype, physical: bool, bytes: []u8, delim: u8) !Argument {
        if (rest.len == 0) {
            if (lines.index == null) return .{ .malformed = true, .eof = true };
            return .{ .malformed = true, .joined = true };
        }
        const first = utf.decode(rest.*).?;
        rest.* = rest.*[first.width..];
        if (first.value != delim) return .{ .malformed = true };
        const closing_char = if (delim == '[') @as(u8, ']') else delim;
        const limit = bytes.len / 4;
        var len: usize = 0;
        var count: usize = 0;
        var continued = false;
        while (count < limit) : (count += 1) {
            if (rest.len == 0) {
                rest.* = lines.next() orelse return .{ .malformed = true, .eof = true };
                continued = true;
                if (physical) r.source.line +|= 1;
                bytes[len] = '\n';
                len += 1;
                continue;
            }
            const rune = utf.decode(rest.*).?;
            const raw = rest.*[0..rune.width];
            rest.* = rest.*[rune.width..];
            if (rune.value == closing_char) break;
            @memcpy(bytes[len..][0..raw.len], raw);
            len += raw.len;
        }
        if (continued) rest.* = try f.expandLine(rest.*, 0, false, true);
        // getname discards an overlong name. getqarg keeps its prefix.
        if (delim == '[' and count == limit) return .{};
        return .{ .bytes = bytes[0..len], .count = count };
    }

    pub fn deviceLength(s: Str) ?usize {
        const first = utf.decode(s) orelse return null;
        const end = std.mem.find(u8, s[first.width..], s[0..first.width]) orelse return null;
        return first.width + end + first.width;
    }
    pub fn text(r: *Renderer, f: anytype, line: Str, lines: anytype, physical: bool) !void {
        r.line_started = r.continued;
        r.continued = false;
        var s = line;
        while (s.len > 0) {
            const escape = r.escape;
            const escaped = escape.len != 0 and std.mem.startsWith(u8, s, escape);
            if (escaped and s.len == r.escape.len and lines.index != null) {
                if (physical) r.source.line +|= 1;
                s = try f.expandLine(lines.next().?, 0, false, true);
                if (s.len == 0 and lines.index == null) return;
                continue;
            }
            if (escaped) {
                s = s[r.escape.len..];
                const next = utf.decode(s) orelse return;
                s = s[next.width..];
                if (next.value > 127) {
                    try r.style(f);
                    r.tab_column +%= 1;
                    try r.put(next.value);
                    continue;
                }
                const c: u8 = @intCast(next.value);
                switch (c) {
                    '!' => {
                        var copied = try f.expandLine(std.mem.trimStart(u8, s, " \t"), 0, true, false);
                        while (utf.decode(copied)) |rune| {
                            copied = copied[rune.width..];
                            if (rune.value == 39 or rune.value == 96 or rune.value == ' ') {
                                try r.literal(rune.value, f.fill);
                            } else try r.put(rune.value);
                        }
                        try r.out.writeByte('\n');
                        r.continued = r.line_started;
                        return;
                    },
                    'X' => {
                        if (deviceLength(s)) |n| {
                            s = s[n..];
                            continue;
                        }
                        if (lines.index == null) {
                            std.debug.print("htmlroff: <no input>: eof in {s}X'...'\n", .{escape});
                        } else {
                            std.debug.print("htmlroff: {s}:{d}: newline in {s}X'...'\n", .{ r.source.path, r.source.line +| 1, escape });
                            try r.out.writeByte('\n');
                            r.continued = r.line_started;
                        }
                        return;
                    },
                    'f', 's' => {
                        if (c == 'f' and s.len > 0 and s[0] == '[') {
                            var bytes: [99 * 4]u8 = undefined;
                            const arg = try r.delimited(f, &s, lines, physical, &bytes, '[');
                            try r.selectFont(f, arg.bytes, r.source.line);
                            if (arg.eof) return;
                        } else if (try r.fontArgument(f, c, &s)) return;
                    },
                    '*' => {
                        // A formatted string can interrupt an ordinary
                        // text line. Its final newline resumes the caller.
                        _ = try r.replay(f, takeName(&s), "");
                    },
                    'n' => {
                        // Font registers are evaluated after preceding
                        // inline font and size escapes on this same line.
                        const key = takeName(&s);
                        if (r.fontRegister(f, key)) |value| {
                            try r.style(f);
                            const reg = f.regs.get(key) orelse @import("troff/register.zig"){};
                            try reg.write(r.out, value);
                        }
                    },
                    'C' => std.debug.print("htmlroff: {s}:{d}: ignoring {s}C\n", .{ r.source.path, r.source.line, r.escape }),
                    '&', '%' => {
                        try r.open(f);
                        r.tab_column +%= 1;
                    },
                    '|', '^', '{', '}' => continue,
                    ' ' => {
                        try r.style(f);
                        r.tab_column +%= 1;
                        try r.put(160);
                    },
                    '0' => {
                        try r.style(f);
                        try r.literal(' ', f.fill);
                    },
                    '<', '>', '@' => {
                        try r.style(f);
                        r.tab_column +%= 1;
                        try r.out.writeByte(if (c == '@') '&' else c);
                    },
                    'c' => {
                        r.line_started = false;
                        if (utf.decode(s)) |discard| s = s[discard.width..] else return;
                    },
                    'u', 'd', 'r' => {
                        const delta = f.value(switch (c) {
                            'u' => "-0.5m",
                            'd' => "0.5m",
                            else => "-1m",
                        }, 'u');
                        try r.setOffset(r.offset +| delta);
                    },
                    'N', 'w', 'h', 'v' => {
                        var bytes: [1023 * 4]u8 = undefined;
                        const arg = try r.delimited(f, &s, lines, physical, &bytes, 39);
                        if (arg.malformed and (c == 'N' or c == 'w')) {
                            const msg = if (c == 'N') try std.fmt.allocPrint(r.a, "malformed {s}N'...'", .{r.escape}) else "no arg for \\w";
                            if (arg.eof) {
                                std.debug.print("htmlroff: <no input>: {s}\n", .{msg});
                            } else {
                                std.debug.print("htmlroff: {s}:{d}: {s}\n", .{ r.source.path, r.source.line +| @as(i64, @intFromBool(arg.joined)), msg });
                            }
                        }
                        if (c == 'w') {
                            try r.style(f);
                            r.tab_column +%= @truncate(std.fmt.count("{d}", .{arg.count}));
                            try r.out.print("{d}", .{arg.count});
                        }
                        if (arg.eof or arg.joined) return;
                        if (c == 'v' and !arg.malformed) try r.setOffset(r.offset +| f.value(arg.bytes, 'u'));
                        if (c != 'N' or arg.malformed) continue;
                        const value = f.value(arg.bytes, 'u');
                        if (value <= 0) continue;
                        if (value == '\n') {
                            try r.newline(f, true);
                            continue;
                        }
                        try r.style(f);
                        try r.literal(if (value > utf.max) 0xfffd else @intCast(value), f.fill);
                    },
                    '(' => {
                        var n: usize = 0;
                        for (0..2) |_| {
                            const rune = utf.decode(s[n..]) orelse {
                                std.debug.print("htmlroff: {s}:{d}: malformed {s}(xx\n", .{ r.source.path, r.source.line +| 1, r.escape });
                                return;
                            };
                            n += rune.width;
                        }
                        try r.style(f);
                        const name = s[0..n];
                        const roman = eq(name, "pl") or eq(name, "eq") or eq(name, "mi");
                        // inroman always emits both font changes, even if
                        // the current font is already Roman.
                        const saved = r.font_number;
                        if (roman) {
                            r.font_number = 1;
                            try r.changeFont(f);
                        }
                        r.tab_column +%= 1;
                        try r.put(try r.lookup(f, name));
                        if (roman) {
                            r.font_number = saved;
                            try r.changeFont(f);
                        }
                        s = s[n..];
                    },
                    else => {
                        try r.style(f);
                        r.tab_column +%= 1;
                        try r.put(if (c == 'e' or c == '\\') utf.decode(escape).?.value else c);
                    },
                }
                continue;
            }
            try r.style(f);
            const c = utf.decode(s).?;
            s = s[c.width..];
            try r.literal(c.value, f.fill);
        }
        if (lines.index == null) {
            r.continued = r.line_started;
            return;
        }
        try r.newline(f, false);
    }
    fn newline(r: *Renderer, f: anytype, generated: bool) !void {
        r.tab_column = 0;
        if (!r.line_started) {
            try r.space(f.spacing);
        } else if (!f.fill or f.center > 0) try r.close();
        if (f.center > 0) f.center -= 1;
        try r.out.writeByte('\n');
        r.line_started = false;
        // Count logical newlines, including blank lines and macro text,
        // after no-fill and centering have closed the current paragraph.
        if (f.input_left > 0) {
            f.input_left -= 1;
            if (f.input_left == 0) try r.runMacro(f, f.input_macro, generated);
        }
    }
};

test "htmlroff devutf symbols and built-in overrides" {
    const t = std.testing;
    const map = GlyphMap.parse(default_map);
    try t.expectEqual('−', map.special("mi"));
    try t.expectEqual('≦', map.special("<="));
    try t.expectEqual('Δ', map.special("*D"));
    try t.expectEqual('⋯', map.special("el"));
    try t.expectEqual(0xfffd, map.special("aa"));
}
