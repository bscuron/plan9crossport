const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const re = @import("regexp.zig");
const Range = re.Span;
const Stamp = @import("metadata.zig").Stamp;
const Args = []const [:0]const u8;
fn span(start: usize, end: usize) Range {
    return .{ .start = start, .end = end };
}
fn next(s: Str, i: usize) usize {
    return if (i >= s.len) s.len + 1 else i + @import("utf.zig").decode(s[i..]).?.width;
}
fn runeCount(s: Str) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (i = next(s, i)) n += 1;
    return n;
}
fn offset(text: Str, count: usize) usize {
    var p: usize = 0;
    for (0..count) |_| {
        if (p == text.len) break;
        p = next(text, p);
    }
    return p;
}
fn back(text: Str, pos: usize) usize {
    var p = pos -| 1;
    while (p > 0 and text[p] & 0xc0 == 0x80) p -= 1;
    return p;
}
fn lineStart(text: Str, pos: usize) usize {
    return if (std.mem.findScalarLast(u8, text[0..pos], '\n')) |i| i + 1 else 0;
}
fn endLine(s: Str, i: usize) usize {
    return if (std.mem.indexOfScalar(u8, s[i..], '\n')) |n| i + n + 1 else s.len;
}
// The +0 address stops at the current line boundary, even at byte zero.
fn lineSuffixEnd(text: Str, pos: usize) usize {
    return if (pos == 0 or text[pos - 1] == '\n') pos else endLine(text, pos);
}
const Parser = struct {
    s: Str,
    fn peek(p: Parser) u8 {
        return if (p.s.len == 0) 0 else p.s[0];
    }
    fn take(p: *Parser) u8 {
        const ch = p.peek();
        if (p.s.len != 0) p.s = p.s[1..];
        return ch;
    }
    fn skip(p: *Parser) void {
        p.s = std.mem.trimStart(u8, p.s, " \t");
    }
    fn noAddress(cmd: u8, rest: Parser) bool {
        return std.mem.findScalar(u8, "!bBDefnquXY", cmd) != null or (cmd == 'c' and rest.peek() == 'd');
    }
    // Reject commands which cannot take an address before opening a lazy
    // file or changing the current selection. Skip escaped regexp delimiters.
    fn checkFileAddress(source: Parser) !void {
        var p = source;
        var can_quote = true;
        while (true) {
            p.skip();
            const c = p.take();
            switch (c) {
                '"', '/', '?' => {
                    if (c == '"' and !can_quote) return error.MissingAddress;
                    while (p.s.len != 0) {
                        const ch = p.take();
                        if (ch == c) break;
                        if (ch == '\\') _ = p.take();
                    }
                },
                '0'...'9', '#', '.', '$', '\'', '+', '-', ',', ';' => {},
                else => {
                    if (noAddress(c, p)) return error.NoAddress;
                    return;
                },
            }
            can_quote = c == ',' or c == ';';
        }
    }
    fn finish(p: *Parser) !void {
        p.skip();
        if (p.s.len != 0) return error.Newline;
    }
    fn num(p: *Parser, default: usize) !usize {
        if (!std.ascii.isDigit(p.peek())) return default;
        var n: usize = 0;
        while (std.ascii.isDigit(p.peek())) n = try std.math.add(usize, try std.math.mul(usize, n, 10), p.take() - '0');
        return n;
    }
    fn delimiter(p: *Parser, acme: bool) Str {
        if (p.peek() == 0) return "";
        // Acme's getch consumes a full Rune, even for command delimiters.
        const value = p.s[0..if (acme) next(p.s, 0) else 1];
        p.s = p.s[value.len..];
        return value;
    }
    fn field(p: *Parser, a: Alloc, delim: Str, kind: enum { pattern, text, replace }) !Str {
        if (delim.len == 0) return error.Delimiter;
        var buf = Io.Writer.Allocating.init(a);
        while (p.s.len > 0) {
            if (std.mem.startsWith(u8, p.s, delim)) {
                p.s = p.s[delim.len..];
                break;
            }
            const ch = p.take();
            if (ch == '\\' and p.s.len != 0) {
                if (std.mem.startsWith(u8, p.s, delim)) {
                    try buf.writer.writeAll(delim);
                    p.s = p.s[delim.len..];
                    continue;
                }
                const c = p.take();
                if (c == 'n') {
                    try buf.writer.writeByte('\n');
                    continue;
                }
                // sam names the full match with &, and reserves \1...\9
                // for captures. Unlike regsub, \0 is the literal digit.
                const unescape = (kind == .text and c == '\\') or (kind == .replace and c == '0');
                if (!unescape) try buf.writer.writeByte('\\');
                try buf.writer.writeByte(c);
            } else try buf.writer.writeByte(ch);
        }
        return buf.written();
    }
};

// Acme regx.c lex treats an unpaired final backslash as a literal.
// Quote it for the shared compiler, keeping getregexp's original lastpat.
fn compilePattern(a: Alloc, pattern: Str, acme_edit: bool) !re.Regex {
    if (acme_edit and (pattern.len - std.mem.trimEnd(u8, pattern, "\\").len) % 2 != 0) {
        const quoted = try std.mem.concat(a, u8, &.{ pattern, "\\" });
        defer a.free(quoted);
        return re.compile(a, quoted, .{});
    }
    return re.compile(a, pattern, .{});
}

const Change = struct { range: Range, text: Str, replace: bool = false };
const acme_rbufsize = (32 * 1024 + 24) / 4; // (Maxblock + IOHDRSZ) / sizeof(Rune)
const Shell = struct {
    env: *const std.process.Environ.Map,
    last: Str = "",
    graphical: bool = false,
    dir: ?Str = null,
    fn capture(shell: *Shell, io: Io, a: Alloc, name: Str, command: Str, input: ?Str) !@import("editorpipe.zig").Result {
        var env = try shell.env.clone(a);
        if (shell.dir) |dir| try env.put("PWD", dir);
        try env.put("samfile", name);
        try env.put("%", name);
        const bin = try std.process.executableDirPathAlloc(io, a);
        const runner = try std.fs.path.join(a, &.{ bin, if (@import("builtin").os.tag == .windows) "9.exe" else "9" });
        return @import("editorpipe.zig").capture(io, a, .{
            .runner = runner,
            .env = &env,
            .dir = shell.dir orelse try std.process.currentPathAlloc(io, a),
            .command = command,
            .input = input,
            .label = "sam",
        });
    }
    fn run(shell: *Shell, e: *Editor, op: u8, command: Str, d: Range) !void {
        const io = e.io orelse return error.Command;
        if (command.len != 0) shell.last = try e.a.dupe(u8, command);
        if (shell.last.len == 0 or std.mem.findScalar(u8, shell.last, 0) != null) return error.Command;
        var arena = std.heap.ArenaAllocator.init(e.scratch);
        defer arena.deinit();
        const a = arena.allocator();
        const result = try shell.capture(io, a, e.name, shell.last, if (op == '|' or op == '>') e.text[d.start..d.end] else null);
        if (result.diagnostics.len != 0) {
            if (shell.graphical) try e.out.writeAll(result.diagnostics) else std.debug.print("{s}", .{result.diagnostics});
        }
        if (op == '|' or op == '<') {
            if (result.success) try e.change(d, try e.a.dupe(u8, result.out));
        } else try e.out.writeAll(result.out);
        if (shell.graphical) try e.out.writeAll("!\n") else if (!e.quiet) std.debug.print("!\n", .{});
    }
};
const Editor = struct {
    shell: ?*Shell = null,
    a: Alloc,
    out: *Io.Writer,
    text: Str,
    dot: Range,
    mark: Range = span(0, 0),
    limit: ?Range = null,
    acme_address: bool = false,
    acme_edit: bool = false,
    acme_views: usize = 1,
    acme_renamed: bool = false,
    allow_marks: bool = true,
    nested: ?*AcmeNested = null,
    unordered: bool = false,
    merged_text: std.ArrayList(u8) = .empty,
    merged_runes: usize = 0,
    last: Str = "",
    changes: std.ArrayList(Change) = .empty,
    owner: ?*Menu = null,
    history: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,
    // sam remembers a clean edit sequence independently of the change
    // marker shown by the file menu. Undo restores the old marker even
    // when its buffer predates the most recent write.
    revision: usize = 0,
    clean_revision: usize = 0,
    next_revision: usize = 1,
    modified: bool = false,
    stamp: ?Stamp = null,
    quiet: bool = true,
    undo_dot: ?Range = null,
    undo_mark: ?Range = null,
    pending_dot: ?struct { at: usize, runes: usize, local: bool = false } = null,
    scratch: Alloc = std.heap.page_allocator,
    loaded: bool = false,
    close_warned: bool = false,
    io: ?Io = null,
    name: Str = "",
    menu_name: ?Str = null,
    fn rename(e: *Editor, name: Str) void {
        // Keep the old menu order while X/Y and grouped undo visit files.
        if (e.owner) |menu| {
            if (e.menu_name == null) e.menu_name = e.name;
            menu.renamed = true;
        }
        e.name = name;
    }
    fn logName(e: *Editor, name: Str) void {
        e.history.items[e.history.items.len - 1].renamed = true;
        e.rename(name);
    }
    const Snapshot = struct { text: Str, name: Str, renamed: bool = false, dot: Range, mark: Range, serial: usize, revision: usize, modified: bool, range_log: []const RangeEdit = &.{} };
    fn snapshot(e: *Editor, dot: Range, serial: usize) Snapshot {
        return .{ .text = e.text, .name = e.name, .dot = dot, .mark = e.mark, .serial = serial, .revision = e.revision, .modified = e.modified };
    }
    fn checkpoint(e: *Editor, dot: Range) !void {
        try e.history.ensureUnusedCapacity(e.a, 1);
        e.checkpointReserved(dot);
    }
    fn checkpointReserved(e: *Editor, dot: Range) void {
        e.history.appendAssumeCapacity(e.snapshot(dot, if (e.owner) |menu| menu.serial else 0));
        e.redo.clearRetainingCapacity();
        e.revision = e.next_revision;
        e.next_revision += 1;
        e.modified = true;
        e.close_warned = false;
        if (e.owner) |menu| menu.quit_warned = false;
    }
    fn latest(e: *Editor, forward: bool) ?usize {
        const entry = (if (forward) e.redo else e.history).getLastOrNull() orelse return null;
        return entry.serial;
    }
    fn restore(e: *Editor, forward: bool, serial: usize) !void {
        const src = if (forward) &e.redo else &e.history;
        const dest = if (forward) &e.history else &e.redo;
        try dest.append(e.a, e.snapshot(e.dot, serial));
        const target = src.pop().?;
        const saved = &dest.items[dest.items.len - 1];
        saved.range_log = target.range_log;
        // fileundo saves dot and mark after undoing the text edits,
        // immediately before restoring the original ranges. Redo then
        // transforms these intermediate positions through the edits again.
        if (!forward and target.range_log.len != 0) {
            saved.mark = e.editedRange(e.mark, target.range_log, e.text, true);
            saved.dot = e.editedRange(e.dot, target.range_log, e.text, true);
        }
        e.text = target.text;
        saved.renamed = target.renamed;
        if (target.renamed) e.rename(target.name);
        e.dot = target.dot;
        e.mark = target.mark;
        e.revision = target.revision;
        e.modified = target.modified;
        e.close_warned = false;
        if (e.dirty()) {
            if (e.owner) |menu| menu.quit_warned = false;
        }
    }
    fn undo(e: *Editor, forward: bool, n: usize) !void {
        for (0..n) |_| {
            const serial = e.latest(forward) orelse break;
            // X and Y visit multiple buffers in one top-level command.
            // Move those whose next history entry belongs to that command.
            if (e.owner) |menu| {
                for (menu.files.items) |other| if (other.latest(forward) == serial) {
                    try other.restore(forward, serial);
                };
            } else try e.restore(forward, serial);
        }
    }
    fn dirty(e: *const Editor) bool {
        return e.revision != e.clean_revision;
    }
    fn clean(e: *Editor) void {
        e.clean_revision = e.revision;
        e.modified = false;
    }
    fn message(e: *Editor, comptime fmt: Str, args: anytype) void {
        if (e.quiet) return;
        if (e.owner) |m| m.message(fmt, args) catch {} else std.debug.print(fmt, args);
    }
    fn status(e: *Editor) void {
        e.message("{c}-. {s}\n", .{ @as(u8, if (e.modified) '\'' else ' '), e.name });
    }
    fn fileCommand(e: *Editor, cmd: u8, raw: Str, supplied: bool, d: Range) !void {
        const io = e.io orelse return error.Command;
        // sam's getname distinguishes an omitted filename from blanks.
        // Only B, b and D accept a list of names.
        const name = std.mem.trimEnd(u8, raw, " \t");
        if (std.mem.findAny(u8, name, " \t") != null) return error.Newline;
        const arg = if (e.owner) |m| try m.fileLabel(name) else name;
        if (cmd == 'n' or cmd == 'f') {
            if (cmd == 'f' and supplied) {
                try e.checkpoint(e.dot);
                if (!std.mem.eql(u8, e.name, arg)) e.stamp = null;
                e.logName(arg);
            }
            e.status();
            return;
        }
        const path = if (supplied) arg else e.name;
        if (path.len == 0) return error.NoName;
        const full = if (e.owner) |m| try m.fullPath(path) else path;
        const cwd = Io.Dir.cwd();
        if (cmd == 'w') {
            const current = Stamp.get(io, full);
            const same = std.mem.eql(u8, path, e.name);
            if (same and current != null and !std.meta.eql(e.stamp, current)) {
                // A second explicit write confirms only this observed revision.
                e.stamp = current;
                e.message("?warning: write might change good version of `{s}'\n", .{path});
                return;
            }
            const bytes = e.text[d.start..d.end];
            // getname logs the first filename as part of the write. Reserve
            // its undo slot before touching the file; a failed save must
            // leave both the name and the previous undo history intact.
            if (e.name.len == 0) try e.history.ensureUnusedCapacity(e.a, 1);
            // writef reports "(new file)" from the buffer's original path,
            // even when the command writes a copy under a different name.
            const new_file = if (same) current == null else e.name.len == 0 or
                Stamp.get(io, if (e.owner) |m| try m.fullPath(e.name) else e.name) == null;
            const saved = Stamp.save(io, full, current, bytes) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir, error.ReadOnlyFileSystem => {
                    e.message("?can't create \"{s}\": {s}\n", .{ path, @import("metadata.zig").errorText(err) });
                    return;
                },
                else => return err,
            };
            if (same or e.name.len == 0) e.stamp = saved;
            if (!e.quiet) {
                e.message("{s}: ", .{path});
                if (new_file) e.message("(new file) ", .{});
                if (d.end != 0 and e.text[d.end - 1] != '\n') e.message("?warning: last char not newline\n", .{});
                e.message("#{d}\n", .{runeCount(bytes)});
            }
            if (e.name.len == 0) {
                e.checkpointReserved(e.dot);
                e.logName(path);
            }
            if (std.mem.eql(u8, path, e.name) and bytes.len == e.text.len) {
                e.clean();
            }
        } else {
            const stamp = Stamp.get(io, full);
            const bytes = cwd.readFileAlloc(io, full, e.a, .unlimited) catch |err| {
                e.message("?can't open \"{s}\": {s}\n", .{ path, @import("metadata.zig").errorText(err) });
                return;
            };
            if (cmd == 'r') {
                if (!e.quiet) e.message("#{d}\n", .{runeCount(bytes)});
                try e.change(d, bytes);
            } else {
                try e.checkpoint(e.dot);
                e.text = bytes;
                e.clean();
                e.stamp = stamp;
                e.logName(path);
                e.dot = span(0, 0);
                e.mark = e.dot;
                e.status();
            }
        }
    }
    // Acme's s_cmd copies each referenced match through a Rune buffer.
    // A final backslash without a following character is literal.
    fn acmeSubstitute(e: *Editor, groups: []const ?re.Span, replacement: Str, out: *Io.Writer) !void {
        var i: usize = 0;
        while (i < replacement.len) : (i += 1) {
            var group: usize = 0;
            if (replacement[i] == '\\' and i + 1 < replacement.len) {
                i += 1;
                if (replacement[i] < '1' or replacement[i] > '9') {
                    try out.writeByte(replacement[i]);
                    continue;
                }
                group = replacement[i] - '0';
            } else if (replacement[i] != '&') {
                try out.writeByte(replacement[i]);
                continue;
            }
            const capture = groups[group] orelse continue;
            const text = e.text[capture.start..capture.end];
            if (text.len > acme_rbufsize and runeCount(text) > acme_rbufsize) {
                if (group == 0) return e.acmeError("right hand side too long in substitution", .{});
                return e.acmeError("replacement string too long", .{});
            }
            try out.writeAll(text);
        }
    }
    fn regex(e: *Editor, p: *Parser, delim: Str) !re.Regex {
        if (delim.len == 0) return error.PatternExpected;
        if (e.owner) |m| return m.regex(p, delim);
        const pat = try p.field(e.a, delim, .pattern);
        if (pat.len != 0) e.last = pat;
        if (e.last.len == 0) return error.NoPattern;
        return compilePattern(e.scratch, e.last, e.acme_edit);
    }
    fn line(e: *Editor, start: usize, n: usize) !Range {
        var pos = start;
        if (n == 0) return span(pos, pos);
        for (1..n) |_| {
            const nbytes = std.mem.findScalar(u8, e.text[pos..], '\n') orelse return error.Address;
            pos += nbytes + 1;
        }
        return span(pos, endLine(e.text, pos));
    }
    // Acme's =, =# and =+ report different endpoints. A terminating
    // newline belongs to its line for = and starts the next line for =+.
    fn acmePosition(e: *Editor, d: Range, suffix: Str) !void {
        const chars = std.mem.eql(u8, suffix, "#");
        const relative = std.mem.eql(u8, suffix, "+");
        if (suffix.len != 0 and !chars and !relative) return error.AcmePosition;
        if (e.name.len > 0) try e.out.print("{s}:", .{e.name});
        const prefix = e.text[0..d.start];
        const selection = e.text[d.start..d.end];
        if (chars) {
            const start = runeCount(prefix);
            try e.out.print("#{d}", .{start});
            if (selection.len != 0) try e.out.print(",#{d}", .{start + runeCount(selection)});
        } else {
            const first = 1 + std.mem.countScalar(u8, prefix, '\n');
            const after = first + std.mem.countScalar(u8, selection, '\n');
            if (relative) {
                try e.out.print("{d}+#{d}", .{ first, runeCount(prefix[lineStart(e.text, d.start)..]) });
                if (after != first) try e.out.print(",{d}+#{d}", .{ after, runeCount(e.text[lineStart(e.text, d.end)..d.end]) });
            } else {
                const last = if (std.mem.endsWith(u8, selection, "\n")) after - 1 else after;
                try e.out.print("{d}", .{first});
                if (last != first) try e.out.print(",{d}", .{last});
            }
        }
        try e.out.writeByte('\n');
    }
    fn searchAddress(e: *Editor, p: *Parser, dot: Range, negative: bool) !Range {
        const delim = p.take();
        const reverse = negative != (delim == '?');
        var r = re.EditorMatcher{ .re = try e.regex(p, &.{delim}) };
        defer r.deinit();
        const mode: re.EditorMatcher.AddressMode = if (e.acme_edit) .acme_edit else if (e.acme_address) .acme else .sam;
        // Acme addr.c passes only lim.q1 to rxexecute. The backwards
        // machine ignores the limit entirely, including when wrapping.
        const limit = if (reverse) null else e.limit;
        const bounds = span(0, if (limit) |lim| lim.end else e.text.len);
        const region = if (reverse) span(0, dot.start) else span(dot.end, bounds.end);
        if (try r.findAddress(e.text, region, reverse, mode)) |match| {
            const at = if (reverse) dot.start else dot.end;
            // sam steps past an empty match at the current address.
            // Advance a whole rune before trying the remaining interval.
            if (e.acme_address or match.start != at or match.end != at) return match;
            if (reverse and at != 0) {
                if (try r.findAddress(e.text, span(0, back(e.text, at)), true, mode)) |prev| return prev;
            } else if (!reverse and at < e.text.len) {
                if (try r.findAddress(e.text, span(next(e.text, at), e.text.len), false, mode)) |after| return after;
            }
        }
        if (limit == null) {
            if (try r.findAddress(e.text, bounds, reverse, mode)) |m| return m;
        }
        return error.Search;
    }
    fn simple(e: *Editor, p: *Parser, dot: Range) !?Range {
        p.skip();
        var d: Range = switch (p.peek()) {
            '.' => blk: {
                _ = p.take();
                break :blk dot;
            },
            '\'' => blk: {
                _ = p.take();
                if (!e.allow_marks) return error.AcmeMarkAddress;
                break :blk e.mark;
            },
            '$' => blk: {
                _ = p.take();
                break :blk span(e.text.len, e.text.len);
            },
            '#' => blk: {
                _ = p.take();
                var i: usize = 0;
                for (0..try p.num(1)) |_| {
                    if (i >= e.text.len) return error.Address;
                    i = next(e.text, i);
                }
                break :blk span(i, i);
            },
            '0'...'9' => try e.line(0, try p.num(0)),
            '+', '-' => dot,
            '/', '?' => try e.searchAddress(p, dot, false),
            else => return null,
        };
        while (true) {
            p.skip();
            const positive = switch (p.peek()) {
                '+', '-' => p.take() == '+',
                '/', '?', '#', '0'...'9' => true,
                else => break,
            };
            // sam's simpleaddr skips blanks before each operand, including after a sign.
            p.skip();
            if (p.peek() == '/' or p.peek() == '?') {
                d = try e.searchAddress(p, d, !positive);
            } else if (p.peek() == '#') {
                _ = p.take();
                var pos = if (positive) d.end else d.start;
                for (0..try p.num(1)) |_| {
                    if (positive) {
                        if (pos >= e.text.len) return error.Address;
                        pos = next(e.text, pos);
                    } else {
                        if (pos == 0) return error.Address;
                        pos -= 1;
                        while (pos > 0 and e.text[pos] & 0xc0 == 0x80) pos -= 1;
                    }
                }
                d = span(pos, pos);
            } else {
                const n = try p.num(1);
                if (n == 0) {
                    d = if (positive) span(d.end, lineSuffixEnd(e.text, d.end)) else span(lineStart(e.text, d.start), d.start);
                } else if (positive) {
                    const from = if (d.end != 0 and e.text[d.end - 1] != '\n') d.end + (std.mem.findScalar(u8, e.text[d.end..], '\n') orelse return error.Address) + 1 else d.end;
                    d = try e.line(from, n);
                } else {
                    const count = std.mem.countScalar(u8, e.text[0..d.start], '\n');
                    if (n > count + 1) return error.Address;
                    d = try e.line(0, count + 1 - n);
                }
            }
        }
        return d;
    }
    fn address(e: *Editor, p: *Parser, dot: Range) !?Range {
        return e.addressFrom(p, dot, null);
    }
    fn addressFrom(e: *Editor, p: *Parser, dot: Range, quoted_from: ?*Editor) !?Range {
        const left = try e.simple(p, dot);
        if (p.peek() != ',' and p.peek() != ';') return left;
        const first = left orelse if (quoted_from != null) dot else span(0, 0);
        var lhs = first;
        var base = dot;
        var base_file = quoted_from orelse e;
        // Acme compoundaddr associates to the right. Each intermediate
        // start must precede the final endpoint, not the next operand.
        var min_end = first.start;
        while (true) {
            if (p.take() == ';') {
                base_file = e;
                base = lhs;
                e.dot = lhs;
            }
            p.skip();
            const quoted_right = p.peek() == '"';
            if (quoted_right) {
                _ = p.take();
                const menu = e.owner orelse return if (e.acme_edit) error.AcmeFileAddress else error.Command;
                const other = try menu.fileAddress(p);
                if (other != e) return if (e.acme_edit) error.DifferentFiles else error.Order;
            } else if (base_file != e) return if (e.acme_edit) error.DifferentFiles else error.Order;
            const right = try e.simple(p, if (quoted_right and e.acme_edit) e.dot else base);
            const more = e.acme_edit and (p.peek() == ',' or p.peek() == ';');
            if (more and right == null and !quoted_right) return error.BadAddress;
            lhs = right orelse if (quoted_right) e.dot else span(e.text.len, e.text.len);
            if (!more) break;
            min_end = @max(min_end, lhs.start);
        }
        if (lhs.end < min_end) return error.Order;
        return span(first.start, lhs.end);
    }
    fn change(e: *Editor, d: Range, s: Str) !void {
        try e.recordChange(d, s, false);
    }
    fn replace(e: *Editor, d: Range, text: Str) !void {
        if (e.acme_edit and text.len > acme_rbufsize) {
            const count = runeCount(text);
            if (count > acme_rbufsize) return e.acmeError("internal error: replacement string too large({d})", .{count});
        }
        try e.recordChange(d, text, true);
    }
    fn recordChange(e: *Editor, d: Range, s: Str, replacing: bool) !void {
        if (d.start == d.end and s.len == 0) return;
        // filemark saves the mark before the first logged edit, even
        // when a later k in the same group changes the active mark.
        if (!e.acme_edit and e.changes.items.len == 0) e.undo_mark = e.mark;
        if (e.changes.items.len != 0) {
            const prev = &e.changes.items[e.changes.items.len - 1];
            if (prev.range.end > d.start) {
                if (!e.acme_edit) return error.Sequence;
                // elogdelete checks the previous end. eloginsert and
                // elogreplace warn only when the start moves backwards.
                if ((!replacing and s.len == 0) or prev.range.start > d.start)
                    try e.owner.?.warnSequence();
                e.unordered = true;
            } else if (e.acme_edit) {
                if (!replacing and !prev.replace and prev.text.len == 0 and s.len == 0 and d.start == prev.range.end) {
                    prev.range.end = d.end;
                    return;
                }
                // elogreplace copies short gaps into the pending record.
                // A later overlapping edit sees this as one replacement.
                if (replacing and prev.replace) {
                    const gap = e.text[prev.range.end..d.start];
                    const n = runeCount(gap);
                    const total = e.merged_runes + n + runeCount(s);
                    if (n < 16 and total < acme_rbufsize) {
                        if (e.merged_text.items.len == 0) try e.merged_text.appendSlice(e.a, prev.text);
                        try e.merged_text.appendSlice(e.a, gap);
                        try e.merged_text.appendSlice(e.a, s);
                        e.merged_runes = total;
                        prev.text = e.merged_text.items;
                        prev.range.end = d.end;
                        return;
                    }
                }
            }
        }
        e.merged_text = .empty;
        e.merged_runes = if (e.acme_edit and replacing) runeCount(s) else 0;
        try e.changes.append(e.a, .{ .range = d, .text = s, .replace = replacing });
    }
    // Keep each run of literal edits together until the next I/O
    // operation or end of command, so elogreplace can merge the run.
    fn flushChanges(e: *Editor, plan: *AcmeNested) !void {
        for (e.changes.items) |edit| try plan.append(e.a, 'c', edit.range, edit.text);
        e.changes.clearRetainingCapacity();
    }
    // elogapply adjusts the existing selection for each deletion and
    // insertion. Only an empty dot at the requested point selects new text.
    fn adjustAcmeSelection(dot: *Range, range: Range, bytes: usize, clipped: bool) void {
        for ([_]*usize{ &dot.start, &dot.end }) |point| {
            if (point.* > range.start) point.* -= @min(range.end, point.*) - range.start;
            if (point.* > range.start) point.* += bytes;
        }
        if (!clipped and dot.start == range.start and dot.end == range.start) dot.end += bytes;
    }
    fn acmeSelection(e: *Editor) Range {
        var dot = e.dot;
        var i = e.changes.items.len;
        while (i != 0) {
            i -= 1;
            const c = e.changes.items[i];
            adjustAcmeSelection(&dot, c.range, c.text.len, false);
        }
        return dot;
    }
    fn beginChanges(e: *Editor) void {
        e.unordered = false;
        e.changes.clearRetainingCapacity();
        e.undo_dot = null;
        e.undo_mark = null;
        e.pending_dot = null;
    }
    // Acme applies its edit log backwards. Overlapping changes can move a
    // later target past EOF, so constrain the original rune addresses at
    // each step. Leave the usual ordered path linear.
    fn applyUnordered(e: *Editor) !Str {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(e.a, e.text);
        var i = e.changes.items.len;
        while (i != 0) {
            i -= 1;
            const edit = e.changes.items[i];
            const start = runeCount(e.text[0..edit.range.start]);
            const lo = offset(buf.items, start);
            const hi = offset(buf.items, runeCount(e.text[0..edit.range.end]));
            const clipped = lo == buf.items.len and start > runeCount(buf.items);
            try buf.replaceRange(e.a, lo, hi - lo, edit.text);
            if (e.acme_edit) {
                adjustAcmeSelection(&e.dot, span(lo, hi), edit.text.len, clipped);
            } else if (i == e.changes.items.len - 1) {
                e.dot = span(lo, lo + edit.text.len);
            } else {
                for ([_]*usize{ &e.dot.start, &e.dot.end }) |point| {
                    if (point.* > lo) point.* = @max(hi, point.*) - hi + lo + edit.text.len;
                }
            }
        }
        return buf.items;
    }
    fn prepare(e: *Editor) !Str {
        try e.history.ensureUnusedCapacity(e.a, 1);
        if (e.unordered) return e.applyUnordered();
        const selection = if (e.acme_edit) e.acmeSelection() else null;
        var result = Io.Writer.Allocating.init(e.a);
        var pos: usize = 0;
        for (e.changes.items) |edit| {
            try result.writer.writeAll(e.text[pos..edit.range.start]);
            const start = result.written().len;
            try result.writer.writeAll(edit.text);
            e.dot = span(start, result.written().len);
            pos = edit.range.end;
        }
        if (selection) |dot| e.dot = dot;
        try result.writer.writeAll(e.text[pos..]);
        return result.written();
    }
    const RangeEdit = struct { start: usize, end: usize, inserted: usize };

    // sam/file.c merges nearby changes into one deletion followed by
    // an insertion at the old end. Keep only the rune counts for replay.
    fn rangeLog(e: *Editor) ![]const RangeEdit {
        if (e.acme_edit or !e.allow_marks) return &.{};
        var log: std.ArrayList(RangeEdit) = .empty;
        var pos: usize = 0;
        var runes: usize = 0;
        for (e.changes.items) |edit| {
            const gap = runeCount(e.text[pos..edit.range.start]);
            const start = runes + gap;
            runes = start + runeCount(e.text[edit.range.start..edit.range.end]);
            pos = edit.range.end;
            const inserted = runeCount(edit.text);
            if (log.items.len != 0) {
                const prev = &log.items[log.items.len - 1];
                if (gap <= 50 and prev.inserted + gap + inserted < 2048) {
                    prev.end = runes;
                    prev.inserted += gap + inserted;
                    continue;
                }
            }
            try log.append(e.a, .{ .start = start, .end = runes, .inserted = inserted });
        }
        return log.items;
    }

    fn editedRange(e: *Editor, r: Range, log: []const RangeEdit, output: Str, replay: bool) Range {
        if (r.end == 0 or log.len == 0) return r;
        return adjustRunes(runeCount(e.text[0..r.start]), runeCount(e.text[r.start..r.end]), log, output, replay);
    }

    // rasp.c shifts dot and mark for a deletion ending at or before
    // them, and for an insertion strictly before them. Undo runs in
    // ascending order, while the first edit and redo run backwards.
    fn adjustRunes(at: usize, width: usize, log: []const RangeEdit, output: Str, replay: bool) Range {
        var start = at;
        if (replay) {
            for (log) |edit| {
                if (edit.start < start) start += edit.end - edit.start;
                if (edit.end + edit.inserted <= start) start -= edit.inserted;
            }
        }
        var i = log.len;
        while (i != 0) {
            i -= 1;
            const edit = log[i];
            if (edit.end < start) start += edit.inserted;
            if (edit.end <= start) start -= edit.end - edit.start;
        }
        const lo = offset(output, start);
        return span(lo, lo + offset(output[lo..], width));
    }

    fn apply(e: *Editor, old: Range, output: Str, log: []const RangeEdit) void {
        e.checkpointReserved(e.undo_dot orelse old);
        const saved = &e.history.items[e.history.items.len - 1];
        saved.range_log = log;
        if (e.undo_mark) |mark| saved.mark = mark;
        e.mark = e.editedRange(e.mark, log, output, false);
        if (e.pending_dot) |dot| {
            if (dot.local) {
                // sam stores the last subcommand's ndot in original
                // coordinates, then applies the merged edits to it.
                // Its width may extend past the old EOF.
                e.dot = adjustRunes(runeCount(e.text[0..dot.at]), dot.runes, log, output, false);
            } else e.selectTransferred(output, dot.at, dot.runes);
        }
        e.text = output;
        e.mark = span(@min(e.text.len, e.mark.start), @min(e.text.len, e.mark.end));
    }
    fn selectTransferred(e: *Editor, output: Str, at: usize, n: usize) void {
        var start = @min(at, output.len);
        while (start > 0 and start < output.len and output[start] & 0xc0 == 0x80) start -= 1;
        var end = start;
        for (0..n) |_| {
            if (end >= output.len) break;
            end = next(output, end);
        }
        e.dot = span(start, end);
    }
    fn execute(e: *Editor, group: *ChangeGroup, script: Str, initial: Range, depth: usize) anyerror!void {
        if (depth > 64) return error.Nesting;
        var p = Parser{ .s = script };
        p.skip();
        if (depth > 0) e.dot = initial;
        if (e.acme_edit and p.s.len == 0) {
            // nl_cmd selects -0 through +0, or the next line if dot
            // already covers complete lines. An addressed newline is exact.
            const first = lineStart(e.text, initial.start);
            const last = lineSuffixEnd(e.text, initial.end);
            if (first == initial.start and last == initial.end) {
                if (last != 0 and e.text[last - 1] != '\n') return error.Address;
                e.dot = try e.line(last, 1);
            } else e.dot = span(first, last);
            return;
        }
        if (p.peek() == '"') {
            const menu = e.owner orelse return error.Command;
            try p.checkFileAddress();
            _ = p.take();
            const selected = try menu.fileAddress(&p);
            try group.stage(selected);
            const old = selected.dot;
            const addr = try selected.addressFrom(&p, old, e);
            // In Acme cmdexec, { takes the addressed rune range but
            // executes its members in the caller's text. Byte offsets
            // cannot be shared between files with different UTF-8 widths.
            if (e.acme_edit and selected != e and p.peek() == '{') {
                if (p.s.len == 1) return;
                const range = addr orelse old;
                const lo = runeCount(selected.text[0..range.start]);
                const hi = lo + runeCount(selected.text[range.start..range.end]);
                if (hi > runeCount(e.text)) return e.acmeError("dot extends past end of buffer during {{ command", .{});
                return e.executeAt(group, p, initial, depth, span(offset(e.text, lo), offset(e.text, hi)));
            }
            // Acme cmdexec changes the target of this command only.
            // Its global curtext (the dot in a filename match) stays put.
            if (!e.acme_edit and !group.file_loop) menu.current = selected;
            return selected.executeAt(group, p, old, depth, addr);
        }
        const addr = try e.address(&p, initial);
        if (e.owner) |menu| {
            if (!e.acme_edit and !group.file_loop) menu.current = e;
        }
        return e.executeAt(group, p, initial, depth, addr);
    }
    fn acmeError(e: *Editor, comptime format: Str, args: anytype) anyerror {
        const menu = e.owner orelse return error.Command;
        menu.acme_error = std.fmt.allocPrint(e.a, "Edit: " ++ format ++ "\n", args) catch return error.OutOfMemory;
        return error.AcmeDiagnostic;
    }
    fn acmeSyntax(e: *Editor, comptime format: Str, args: anytype) anyerror {
        const err = e.acmeError(format, args);
        return if (err == error.AcmeDiagnostic) error.AcmeSyntax else err;
    }
    fn acmeFilename(e: *Editor, token: Str) !void {
        const menu = e.owner.?;
        // collecttoken(wordx) preserves leading blanks. A bare f prints
        // the name, while f followed only by blanks clears it.
        if (token.len != 0 and e.nested != null) {
            var words = std.mem.tokenizeAny(u8, token, " \t");
            const file = words.next() orelse "";
            if (words.next()) |extra| return e.acmeSyntax("newline expected (saw {s})", .{extra[0..next(extra, 0)]});
            if (std.mem.findAny(u8, file, "\x00\r\n") != null) return error.BadName;
            const name = if (file.len == 0 or std.fs.path.isAbsolute(file)) file else blk: {
                const dir = if (std.mem.endsWith(u8, e.name, "/")) e.name else std.fs.path.dirname(e.name) orelse "";
                if (std.fs.path.isAbsolute(dir)) break :blk try std.fs.path.resolve(e.a, &.{ dir, file });
                const buf = if (dir.len == 0) try e.a.dupe(u8, file) else try std.mem.concat(e.a, u8, &.{ dir, "/", file });
                if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, buf, '\\', '/');
                break :blk @import("path.zig").cleanname(buf);
            };
            if (name.len != 0) for (menu.files.items) |other| {
                if (other == e or !std.mem.eql(u8, other.name, name)) continue;
                for (0..other.acme_views) |_| try e.out.print("warning: duplicate file name \"{s}\"\n", .{name});
            };
            if (!std.mem.eql(u8, e.name, name)) {
                // A pending operation still refers to the earlier tag.
                if (e.nested.?.op != 0) return error.MixedCommands;
                e.name = name;
                e.acme_renamed = true;
                e.modified = true;
            }
        } else if (std.mem.trim(u8, token, " \t").len != 0) return error.Command;
        try e.out.print("{c}+{c} {s}\n", .{ @as(u8, if (e.modified) '\'' else ' '), @as(u8, if (menu.current == e) '.' else ' '), e.name });
    }
    fn acmeTransfer(e: *Editor, target: *Editor, p: *Parser, quoted: bool, source: Range, moving: bool) !void {
        // Acme parses a simple destination address. Copy uses its end,
        // but move checks the whole destination for overlap in this file.
        const dest = (try target.simple(p, target.dot)) orelse if (quoted) target.dot else return e.acmeSyntax("bad address", .{});
        if (p.peek() == '.' or p.peek() == '$' or p.peek() == '\'' or p.peek() == '"') return e.acmeSyntax("bad address syntax", .{});
        if (p.s.len != 0) return e.acmeSyntax("newline expected (saw {s})", .{p.s[0..next(p.s, 0)]});
        const text = e.text[source.start..source.end];
        const insertion = span(dest.end, dest.end);
        if (!moving) return target.change(insertion, text);
        if (target != e or source.end <= dest.start) {
            try e.change(source, "");
            try target.change(insertion, text);
        } else if (source.start >= dest.end) {
            try target.change(insertion, text);
            try e.change(source, "");
        } else if (source.start != dest.start or source.end != dest.end) {
            return e.acmeError("move overlaps itself", .{});
        }
        // The edit log adjusts both existing selections as it applies.
    }
    fn executeAt(e: *Editor, group: *ChangeGroup, rest: Parser, initial: Range, depth: usize, addr: ?Range) anyerror!void {
        // filemark saves dot at the first logged edit. Loops, braces and
        // conditionals install their own dot before invoking a subcommand.
        // The same selection is restored on rollback and on undo.
        // A semicolon address can move dot again before the edit.
        const dot_before = e.dot;
        const capture = !e.acme_edit and e.changes.items.len == 0;
        defer {
            if (capture and e.undo_dot == null and e.changes.items.len != 0) e.undo_dot = dot_before;
        }
        var p = rest;
        p.skip();
        const cmd = p.take();
        if (e.acme_edit) switch (cmd) {
            '=' => return e.acmePosition(addr orelse initial, p.s),
            'f' => return if (addr != null) error.NoAddress else e.acmeFilename(p.s),
            '!', 'k', 'n', 'q' => return e.acmeSyntax("unknown command {c}", .{cmd}),
            '}' => return e.acmeSyntax("right brace with no left brace", .{}),
            else => {},
        };
        const blank = std.ascii.isWhitespace(p.peek());
        p.skip();
        const d = addr orelse initial;
        const s = e.text[d.start..d.end];
        if (addr != null and Parser.noAddress(cmd, p)) return error.NoAddress;
        if (std.mem.findScalar(u8, "efrw", cmd) != null and p.s.len > 0 and !blank) return error.Blank;
        if (std.mem.findScalar(u8, "dpkqn", cmd) != null) {
            if (e.acme_edit and p.s.len != 0) return e.acmeSyntax("newline expected (saw {s})", .{p.s[0..next(p.s, 0)]});
            try p.finish();
        }
        const conditional = e.acme_edit and std.mem.findScalar(u8, "gvxy{", cmd) != null;
        if (!conditional and cmd != '=' and cmd != 'k' and cmd != 'w' and cmd != '>' and cmd != '!' and cmd != 'm' and cmd != 't') e.dot = d;
        if ((depth > 0 or group.file_loop) and std.mem.findScalar(u8, "<>|erw", cmd) != null) {
            if (e.nested) |plan| {
                // cmdname marks the file immediately, so w_cmd refuses
                // even an explicit destination after a rename.
                if (e.acme_renamed and cmd == 'w') return e.acmeError("can't write file with pending modifications", .{});
                const where = if (cmd == 'e' or (cmd == 'w' and addr == null)) span(0, e.text.len) else d;
                // Move earlier literal changes into the deferred stream
                // only when this group actually needs file or shell I/O.
                try e.flushChanges(plan);
                try plan.append(e.a, cmd, where, p.s);
                // Deferred reads can fail after a later p, = or f has
                // already staged output. Retain only earlier reports.
                plan.ranges.items[plan.ranges.items.len - 1].output_end = e.out.end;
                // Keep a shell command as the running job's label, even
                // when the first operation in the group is file I/O.
                if (plan.op == 0 or (!plan.hasShell() and std.mem.findScalar(u8, "<>|", cmd) != null)) {
                    plan.op = cmd;
                    plan.arg = p.s;
                }
                return;
            }
        }
        switch (cmd) {
            0 => if (!e.acme_edit and (addr == null or depth != 0 or e.shell == null or !e.shell.?.graphical)) try e.out.writeAll(s),
            'p' => try e.out.writeAll(s),
            'X', 'Y' => {
                const has_pattern = !blank and p.s.len != 0;
                if (e.acme_edit) {
                    // Only X followed by whitespace can omit its filter.
                    if (cmd == 'Y' or has_pattern) {
                        const delim = p.peek();
                        if (delim == 0) return e.acmeSyntax("no address", .{});
                        if (std.ascii.isAlphanumeric(delim) or delim == '\\') return e.badDelimiter(delim);
                    }
                    if (group.file_loop) return e.acmeError("can't nest {c} command", .{cmd});
                }
                try (e.owner orelse return error.Command).fileLoop(group, cmd, &p, has_pattern);
            },
            '!', '|', '>', '<' => try (e.shell orelse return error.Command).run(e, cmd, p.s, d),
            'w', 'e', 'r', 'n', 'f' => {
                if (depth > 0 and cmd != 'r') return error.Command;
                try e.fileCommand(cmd, p.s, blank, addr orelse if (cmd == 'w') span(0, e.text.len) else d);
            },
            '{' => {
                while (p.s.len != 0) {
                    if (e.acme_edit and p.peek() == '@') {
                        _ = p.take();
                        const n = try p.num(0);
                        if (p.take() != ':' or n > p.s.len) return error.Command;
                        e.owner.?.last_pattern = p.s[0..n];
                        p.s = p.s[n..];
                    }
                    const len = try p.num(0);
                    if (p.take() != ':' or len > p.s.len) return error.Command;
                    if (e.acme_edit) e.dot = d;
                    try e.execute(group, p.s[0..len], d, depth + 1);
                    p.s = p.s[len..];
                }
            },
            'k' => if (!e.allow_marks) return error.AcmeMarkCommand else {
                e.mark = d;
            },
            'd' => {
                if (e.acme_edit) e.dot = span(d.start, d.start) else e.pending_dot = .{ .at = d.start, .runes = 0, .local = true };
                try e.change(d, "");
            },
            'a', 'i', 'c' => {
                const ch = p.peek();
                if (std.ascii.isAlphanumeric(ch) or ch == '\\') return e.badDelimiter(ch);
                const delim = p.delimiter(e.acme_edit);
                const value = try p.field(e.a, delim, .text);
                try p.finish();
                if (!e.acme_edit) e.pending_dot = .{ .at = if (cmd == 'i') d.start else d.end, .runes = runeCount(value), .local = true };
                if (cmd == 'c') {
                    try e.replace(d, value);
                } else {
                    const at = if (cmd == 'a') d.end else d.start;
                    if (e.acme_edit) e.dot = span(at, at);
                    try e.change(span(at, at), value);
                }
            },
            'm', 't' => {
                const quoted = p.peek() == '"';
                const target = if (quoted) blk: {
                    _ = p.take();
                    break :blk try (e.owner orelse return error.Command).fileAddress(&p);
                } else e;
                if (target != e) try group.stage(target);
                if (e.acme_edit) return e.acmeTransfer(target, &p, quoted, d, cmd == 'm');
                const dest = (try target.addressFrom(&p, target.dot, if (quoted) e else null)) orelse if (quoted) target.dot else return error.MissingAddress;
                try p.finish();
                const to = dest.end;
                const moving = cmd == 'm';
                // sam compares move addresses numerically even for different
                // files. Convert the destination to the source's byte units.
                const position = if (moving and target != e) offset(e.text, runeCount(target.text[0..to])) else to;
                if (moving and position > d.start and position < d.end) return error.Overlap;
                // sam sizes the post-command dot from the previous selection,
                // independently of the explicit source address.
                const n = runeCount(e.text[initial.start..initial.end]);
                if (target != e) {
                    if (depth != 0) e.dot = initial;
                    try target.change(span(to, to), s);
                    if (moving) try e.change(d, "");
                    if (target.pending_dot) |*dot| dot.runes = n else target.pending_dot = .{ .at = to, .runes = n };
                    if (moving and e.pending_dot == null) e.pending_dot = .{ .at = if (position >= d.end) d.start else initial.start, .runes = n };
                } else {
                    if (moving and to >= d.end) try e.change(d, "");
                    try e.change(span(to, to), s);
                    if (moving and to < d.end) try e.change(d, "");
                    e.pending_dot = .{ .at = to, .runes = n, .local = true };
                }
            },
            '=' => {
                if (e.quiet) return;
                const chars = p.peek() == '#';
                if (chars) _ = p.take();
                try p.finish();
                if (!chars) {
                    const first = std.mem.countScalar(u8, e.text[0..d.start], '\n') + 1;
                    const last = first + std.mem.countScalar(u8, s, '\n') - @as(usize, @intFromBool(std.mem.endsWith(u8, s, "\n")));
                    e.message("{d}", .{first});
                    if (last > first) e.message(",{d}", .{last});
                    e.message("; ", .{});
                }
                const start = runeCount(e.text[0..d.start]);
                e.message("#{d}", .{start});
                if (s.len != 0) e.message(",#{d}", .{start + runeCount(s)});
                e.message("\n", .{});
            },
            'u' => {
                if (depth != 0) return error.Command;
                const forward = p.peek() == '-';
                if (forward) _ = p.take();
                p.skip();
                const count = try p.num(1);
                try p.finish();
                try e.undo(forward, count);
            },
            'g', 'v', 'x', 'y', 's' => {
                // Only iteration suppresses failed substitutions. Braces
                // and g/v conditionals leave the outer error policy intact.
                const was_looping = group.text_loop;
                defer group.text_loop = was_looping;
                if (cmd == 'x' or cmd == 'y') group.text_loop = true;
                if (cmd == 'x' and (p.peek() == 0 or blank)) {
                    var pos = d.start;
                    while (pos < d.end) {
                        const stop = @min(d.end, endLine(e.text, pos));
                        try e.execute(group, if (e.acme_edit and p.s.len == 0) "p" else p.s, span(pos, stop), depth + 1);
                        pos = stop;
                    }
                    return;
                }
                const nth = if (cmd == 's' and (!e.acme_edit or !blank)) @max(1, try p.num(1)) else 1;
                if (cmd == 's' and e.acme_edit) p.skip();
                const ch = p.peek();
                if (std.ascii.isAlphanumeric(ch) or ch == '\\') return e.badDelimiter(ch);
                const delim = p.delimiter(e.acme_edit);
                var r = re.EditorMatcher{ .re = try e.regex(&p, delim) };
                defer r.deinit();
                if (e.acme_edit and cmd != 's' and std.mem.trim(u8, p.s, " \t").len == 0) p.s = "p";
                // Acme rxexecute supplies NUL at the range limit. Keep
                // the prefix for ^, but hide any following newline from $.
                const input = if (e.acme_edit) e.text[0..d.end] else e.text;
                if (cmd == 'g' or cmd == 'v') {
                    if ((try r.findText(input, d, if (e.acme_edit) .acme_edit else .sam) != null) == (cmd == 'g')) try e.execute(group, p.s, d, depth + 1);
                    return;
                }
                const replacement = if (cmd == 's') try p.field(e.a, delim, .replace) else "";
                const global = p.peek() == 'g';
                if (cmd == 's') {
                    if (global) _ = p.take();
                    if (e.acme_edit) {
                        p.skip();
                        if (p.s.len != 0) return e.acmeSyntax("newline expected (saw {s})", .{p.s[0..next(p.s, 0)]});
                    }
                    try p.finish();
                }
                var sub_width = if (!e.acme_edit and cmd == 's') runeCount(s) else 0;
                var pos = d.start;
                var prev = d.start;
                var n: usize = 0;
                while (pos <= d.end) {
                    const m = try r.findText(input, span(pos, d.end), if (e.acme_edit) .acme_edit else .sam) orelse break;
                    const hit = m.groups[0].?;
                    pos = if (hit.start == hit.end) next(input, hit.end) else hit.end;
                    // Acme looper starts y with a previous match at the range start.
                    if (hit.start == hit.end and prev == hit.end and (n > 0 or (e.acme_edit and cmd == 'y'))) continue;
                    n += 1;
                    if (cmd == 's') {
                        if (n >= nth) {
                            var value = Io.Writer.Allocating.init(e.a);
                            if (e.acme_edit)
                                try e.acmeSubstitute(&m.groups, replacement, &value.writer)
                            else
                                try m.substitute(e.text, replacement, &value.writer);
                            if (!e.acme_edit) sub_width = sub_width - runeCount(e.text[hit.start..hit.end]) + runeCount(value.written());
                            try e.replace(hit, value.written());
                            if (!global) break;
                        }
                    } else try e.execute(group, p.s, if (cmd == 'x') hit else span(prev, hit.start), depth + 1);
                    prev = hit.end;
                }
                // Acme emits the tail only on search failure, not after stepping past the end.
                if (cmd == 'y' and (!e.acme_edit or pos <= d.end)) try e.execute(group, p.s, span(prev, d.end), depth + 1);
                if (!e.acme_edit and cmd == 's') e.pending_dot = .{ .at = d.start, .runes = sub_width, .local = true };
                if (cmd == 's' and n < nth and !group.text_loop and !group.file_loop) return error.Substitution;
            },
            '}' => return error.UnmatchedBrace,
            else => {
                if (e.acme_edit) return e.acmeSyntax("unknown command {s}", .{rest.s[0..next(rest.s, 0)]});
                if (e.owner == null) return error.Command;
                e.message("?unknown command `{c}'\n", .{cmd});
                return error.Reported;
            },
        }
    }
    fn badDelimiter(e: *Editor, delim: u8) !void {
        if (e.acme_edit) return e.acmeSyntax("bad delimiter {c}\n", .{delim});
        if (e.owner == null) return error.Delimiter;
        e.message("?bad delimiter `{c}'\n", .{delim});
        return error.Reported;
    }
    fn command(e: *Editor, script: Str) !void {
        var group = ChangeGroup{ .a = e.scratch };
        defer group.deinit();
        try group.run(e, script);
        try group.commit();
    }
};

// Addresses used by all iterations of an X or Y command refer to the
// pre-command contents, even if multiple source files share a destination.
const ChangeGroup = struct {
    a: Alloc,
    file_loop: bool = false,
    text_loop: bool = false,
    entries: std.ArrayList(struct { editor: *Editor, old: Range, original: Str, output: ?Str = null, range_log: []const Editor.RangeEdit = &.{} }) = .empty,
    fn deinit(g: *ChangeGroup) void {
        for (g.entries.items) |entry| {
            // A direct reload or undo may have replaced the buffer.
            const text = entry.editor.text;
            if (text.ptr == entry.original.ptr and text.len == entry.original.len) {
                entry.editor.dot = entry.editor.undo_dot orelse entry.old;
                if (entry.editor.undo_mark) |mark| entry.editor.mark = mark;
            }
        }
        g.entries.deinit(g.a);
    }
    fn stage(g: *ChangeGroup, e: *Editor) !void {
        for (g.entries.items) |entry| if (entry.editor == e) return;
        try g.entries.append(g.a, .{ .editor = e, .old = e.dot, .original = e.text });
        e.beginChanges();
    }
    fn run(g: *ChangeGroup, e: *Editor, script: Str) !void {
        try g.stage(e);
        try e.execute(g, script, e.dot, 0);
    }
    fn commit(g: *ChangeGroup) !void {
        // Build each result and reserve every history slot before changing
        // any file. On error deinit restores the pre-command selections.
        for (g.entries.items) |*entry| {
            if (entry.editor.changes.items.len != 0) {
                entry.output = try entry.editor.prepare();
                entry.range_log = try entry.editor.rangeLog();
            }
        }
        for (g.entries.items) |entry| {
            if (entry.output) |output| entry.editor.apply(entry.old, output, entry.range_log);
        }
        g.entries.clearRetainingCapacity();
    }
};

fn readLine(a: Alloc, r: *Io.Reader) !?Str {
    var buf = Io.Writer.Allocating.init(a);
    const n = try r.streamDelimiterEnding(&buf.writer, '\n');
    if (r.bufferedLen() > 0) r.toss(1) else if (n == 0) return null;
    return buf.written();
}
const Continuation = enum { done, group, close, text };
fn continuation(a: Alloc, line: Str) !Continuation {
    const trimmed = std.mem.trimEnd(u8, line, " \t");
    if (trimmed.len == 0) return .done;
    if (std.mem.findScalar(u8, "bBD", trimmed[0]) != null or std.mem.startsWith(u8, trimmed, "cd")) return .done;
    // A shell command ending in a, c or i is not a multi-line edit.
    var address = Parser{ .s = trimmed };
    while (address.s.len != 0) {
        switch (address.take()) {
            ' ', '\t', '0'...'9', ',', ';', '.', '$', '\'', '+', '-', '#' => {},
            '/', '?', '"' => |delim| _ = try address.field(a, &.{delim}, .pattern),
            'X', 'Y' => if (address.peek() != 0 and !std.ascii.isWhitespace(address.peek())) {
                const delim = address.delimiter(false);
                _ = try address.field(a, delim, .pattern);
            },
            '!', '|', '<', '>', 'e', 'f', 'r', 'w', 'b', 'B', 'D' => return .done,
            else => break,
        }
    }
    const op = trimmed[trimmed.len - 1];
    if (op == '{') return .group;
    if (op != 'a' and op != 'c' and op != 'i') return .done;
    if (trimmed.len > 1 and std.mem.indexOfScalar(u8, "0123456789,+-.$;' /?", trimmed[trimmed.len - 2]) == null) return .done;
    return .text;
}
// Acme parses all patterns before executing a group, including addresses
// discarded at a closing brace and members skipped by a conditional.
const AcmePatterns = struct {
    last: Str,
    reuses: usize = 0,
    fn read(self: *AcmePatterns, a: Alloc, p: *Parser, delim: Str) !void {
        const pattern = try p.field(a, delim, .pattern);
        if (pattern.len != 0) {
            self.last = pattern;
        } else self.reuses += 1;
    }
};
// In Acme the first member may immediately follow the opening brace.
// Only a brace in command position starts a group. A regexp or text
// operand can itself contain a brace.
fn acmeContinuation(a: Alloc, line: Str, end: *usize, patterns: *AcmePatterns) !Continuation {
    var p = Parser{ .s = line };
    var prev: u8 = 0;
    var can_close = true;
    var missing_pattern = false;
    while (p.s.len != 0) {
        const ch = p.take();
        const first = prev == 0 or prev == ',' or prev == ';';
        switch (ch) {
            '{' => {
                end.* = line.len - p.s.len;
                return .group;
            },
            '}' => {
                // parsecmd reads a closing address (including lastpat)
                // but never searches for it or changes the selection.
                p.skip();
                if (!can_close or p.s.len != 0) return .done;
                if (missing_pattern) return error.NoPattern;
                return .close;
            },
            'a', 'i', 'c' => return if (std.mem.trim(u8, p.s, " \t").len == 0) .text else .done,
            ' ', '\t' => continue,
            '0'...'9', '+', '-', '#' => {},
            ',', ';' => if (prev == ',' or prev == ';') {
                can_close = false;
            },
            '.', '$', '\'' => if (!first and prev != '"') {
                can_close = false;
            },
            '/', '?', '"' => {
                if (ch == '"' and !first) can_close = false;
                try patterns.read(a, &p, &.{ch});
                if (patterns.last.len == 0) missing_pattern = true;
            },
            'm', 't' => can_close = false,
            'x', 'X', 'y', 'Y', 'g', 'v', 's' => |cmd| {
                can_close = false;
                if (cmd == 's') _ = try p.num(1);
                if ((cmd == 'x' or cmd == 'X') and std.ascii.isWhitespace(p.peek())) continue;
                p.skip();
                const delim = p.delimiter(true);
                if (delim.len == 0 or std.ascii.isAlphanumeric(delim[0]) or delim[0] == '\\') return .done;
                try patterns.read(a, &p, delim);
                if (cmd == 's') return .done;
            },
            else => return .done,
        }
        prev = ch;
    }
    return .done;
}
fn readCommand(a: Alloc, r: *Io.Reader, depth: usize) anyerror!?Str {
    return readCommandFrom(a, r, depth, null, null);
}
fn readCommandFrom(a: Alloc, r: *Io.Reader, depth: usize, patterns: ?*AcmePatterns, first: ?Str) anyerror!?Str {
    const acme = patterns != null;
    if (depth > 64) return error.Nesting;
    const line = first orelse try readLine(a, r) orelse return null;
    const trimmed = std.mem.trimEnd(u8, line, " \t");
    var end = trimmed.len;
    const kind = if (acme) try acmeContinuation(a, line, &end, patterns.?) else try continuation(a, line);
    if (kind == .close) return if (depth == 0) line else null;
    if (kind == .done) return line;
    if (kind == .group) {
        var script = Io.Writer.Allocating.init(a);
        try script.writer.writeAll(line[0..end]);
        const tail = std.mem.trimStart(u8, line[end..], " \t");
        var pending: ?Str = if (tail.len != 0) tail else null;
        var after_member = false;
        while (true) {
            const previous = if (patterns) |state| state.* else AcmePatterns{ .last = "" };
            const part = try readCommandFrom(a, r, depth + 1, patterns, pending) orelse break;
            pending = null;
            const member = std.mem.trim(u8, part, " \t");
            if (!acme and std.mem.eql(u8, member, "}")) break;
            // Acme parsecmd consumes one optional newline between members.
            if (acme and after_member and member.len == 0) {
                after_member = false;
                continue;
            }
            after_member = true;
            // getregexp binds empty patterns during parsing, including
            // after skipped commands. Keep that binding on each replay.
            if (patterns) |state| if (state.reuses != previous.reuses)
                try script.writer.print("@{d}:{s}", .{ previous.last.len, previous.last });
            try script.writer.print("{d}:", .{part.len});
            try script.writer.writeAll(part);
        }
        return script.written();
    }
    var command = Io.Writer.Allocating.init(a);
    try command.writer.writeAll(trimmed);
    try command.writer.writeByte('/');
    while (try readLine(a, r)) |text| {
        if (std.mem.eql(u8, text, ".")) break;
        for (text) |ch| {
            if (ch == '/' or ch == '\\') try command.writer.writeByte('\\');
            try command.writer.writeByte(ch);
        }
        try command.writer.writeByte('\n');
    }
    try command.writer.writeByte('/');
    return command.written();
}
const Menu = struct {
    acme_error: ?Str = null,
    sequence_warned: bool = false,
    renamed: bool = false,
    quit_warned: bool = false,
    serial: usize = 0,
    shell: Shell,
    a: Alloc,
    io: Io,
    out: *Io.Writer,
    scratch: Alloc,
    files: std.ArrayList(*Editor) = .empty,
    current: ?*Editor = null,
    last_pattern: Str = "",
    fn warnSequence(m: *Menu) !void {
        if (!m.sequence_warned) try m.out.writeAll("warning: changes out of sequence\n");
        m.sequence_warned = true;
    }
    fn regex(m: *Menu, p: *Parser, delim: Str) !re.Regex {
        if (delim.len == 0) return error.PatternExpected;
        const pattern = try p.field(m.a, delim, .pattern);
        if (pattern.len != 0) m.last_pattern = pattern;
        if (m.last_pattern.len == 0) return error.NoPattern;
        return compilePattern(m.scratch, m.last_pattern, if (m.current) |e| e.acme_edit else false);
    }
    fn fullPath(m: *Menu, name: Str) !Str {
        if (m.shell.dir) |dir| return std.fs.path.resolve(m.a, &.{ dir, name });
        return name;
    }
    fn relative(absolute: Str, dir: Str) Str {
        if (!std.mem.startsWith(u8, absolute, dir) or absolute.len <= dir.len) return absolute;
        if (std.fs.path.isSep(dir[dir.len - 1])) return absolute[dir.len..];
        if (std.fs.path.isSep(absolute[dir.len])) return absolute[dir.len + 1 ..];
        return absolute;
    }
    fn fileLabel(m: *Menu, name: Str) !Str {
        if (name.len == 0) return "";
        const dir = m.shell.dir orelse return name;
        return relative(try m.fullPath(name), dir);
    }
    fn changeDir(m: *Menu, arg: Str) !void {
        const dest = if (arg.len == 0) m.shell.env.get("HOME") orelse m.shell.env.get("USERPROFILE") orelse return error.NoName else arg;
        const path = try m.fullPath(dest);
        var dir = Io.Dir.cwd().openDir(m.io, path, .{}) catch |err| return m.message("chdir: ?I/O error: \"{s}\"\n", .{@import("metadata.zig").errorText(err)});
        dir.close(m.io);
        // Keep the editor's directory local. Updating process cwd would also
        // move relative namespace services and other threads' file lookups.
        var names = std.StringHashMapUnmanaged(Str).empty;
        defer names.deinit(m.scratch);
        const update = struct {
            fn run(menu: *Menu, map: *std.StringHashMapUnmanaged(Str), to: Str, name: Str) !Str {
                if (name.len == 0) return "";
                const entry = try map.getOrPut(menu.scratch, name);
                if (!entry.found_existing) entry.value_ptr.* = relative(try menu.fullPath(name), to);
                return entry.value_ptr.*;
            }
        }.run;
        for (m.files.items) |e| {
            e.name = try update(m, &names, path, e.name);
            for (e.history.items) |*entry| entry.name = try update(m, &names, path, entry.name);
            for (e.redo.items) |*entry| entry.name = try update(m, &names, path, entry.name);
        }
        m.shell.dir = path;
        std.mem.sort(*Editor, m.files.items, {}, struct {
            fn less(_: void, a: *Editor, b: *Editor) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        try m.message("!\n", .{});
    }
    fn find(m: *Menu, path: Str) ?*Editor {
        for (m.files.items) |e| if (std.mem.eql(u8, e.name, path)) return e;
        return null;
    }
    fn add(m: *Menu, name: Str) !*Editor {
        const path = try m.fileLabel(name);
        if (m.find(path)) |e| return e;
        return m.create(path);
    }
    fn create(m: *Menu, path: Str) !*Editor {
        const e = try m.a.create(Editor);
        e.* = .{ .owner = m, .shell = &m.shell, .io = m.io, .name = path, .a = m.a, .scratch = m.scratch, .quiet = false, .out = m.out, .text = "", .dot = span(0, 0) };
        try m.files.ensureUnusedCapacity(m.a, 1);
        m.insertName(e);
        return e;
    }
    fn insertName(m: *Menu, e: *Editor) void {
        // sortname inserts after identical names so b finds the oldest.
        var at: usize = 0;
        var duplicate = false;
        for (m.files.items) |other| {
            const name = other.menu_name orelse other.name;
            if (std.mem.lessThan(u8, e.name, name)) break;
            if (std.mem.eql(u8, e.name, name)) duplicate = true;
            at += 1;
        }
        m.files.insertAssumeCapacity(at, e);
        if (duplicate) e.message("?warning: duplicate file name `{s}'\n", .{e.name});
    }
    fn sortRenamed(m: *Menu) void {
        if (!m.renamed) return;
        m.renamed = false;
        var i: usize = 0;
        while (i < m.files.items.len) {
            if (m.files.items[i].menu_name == null) {
                i += 1;
                continue;
            }
            const e = m.files.orderedRemove(i);
            e.menu_name = null;
            m.insertName(e);
        }
    }
    fn matches(m: *Menu, e: *Editor, pattern: *const re.Regex) !bool {
        // File expressions match the entire menu line, including its
        // changed/current flags and the newline after the name.
        const label = try std.fmt.allocPrint(m.scratch, "{c}{c}{c} {s}\n", .{ @as(u8, if (e.modified) '\'' else ' '), @as(u8, if (e.acme_edit) '+' else '-'), @as(u8, if (m.current == e) '.' else ' '), e.name });
        defer m.scratch.free(label);
        return try pattern.find(label, 0) != null;
    }
    fn display(m: *Menu, e: *Editor) void {
        e.message("{c}-{c} {s}\n", .{ @as(u8, if (e.modified) '\'' else ' '), @as(u8, if (e == m.current) '.' else ' '), e.name });
    }
    fn load(m: *Menu, e: *Editor) void {
        if (e.loaded) return;
        e.loaded = true;
        m.display(e);
        if (e.name.len == 0) return;
        const full = m.fullPath(e.name) catch return;
        const stamp = Stamp.get(m.io, full);
        e.text = Io.Dir.cwd().readFileAlloc(m.io, full, m.a, .unlimited) catch |err| {
            e.message("?can't open \"{s}\": {s}\n", .{ e.name, @import("metadata.zig").errorText(err) });
            return;
        };
        e.stamp = stamp;
        e.clean();
    }
    fn dirty(m: *Menu) bool {
        for (m.files.items) |e| if (e.dirty()) return true;
        return false;
    }
    // sam's quitok survives read-only commands. A later change to any
    // buffer, including restoring a dirty revision, requires another q.
    fn canQuit(m: *Menu) bool {
        if (m.quit_warned or !m.dirty()) return true;
        m.quit_warned = true;
        return false;
    }
    fn message(m: *Menu, comptime fmt: Str, args: anytype) !void {
        if (m.shell.graphical) try m.out.print(fmt, args) else std.debug.print(fmt, args);
    }
    fn remove(m: *Menu, target: *Editor) !bool {
        if (target.dirty() and !target.close_warned) {
            target.close_warned = true;
            try m.message("?changes to \"{s}\"\n", .{if (target.name.len == 0) "nameless file" else target.name});
            return false;
        }
        for (m.files.items, 0..) |file, i| if (file == target) {
            _ = m.files.orderedRemove(i);
            if (m.current == file) m.current = null;
            return true;
        };
        return false;
    }
    fn fileList(m: *Menu, op: u8, raw: Str) !void {
        // closefiles closes the current file only for a bare D. A blank
        // file list is significant to all three commands.
        if (raw.len == 0) {
            if (op == 'D') {
                _ = try m.remove(m.current orelse return error.NoFile);
                return;
            }
            return error.Blank;
        }
        if (raw[0] != ' ' and !(op == 'B' and raw[0] == '\t')) return error.Blank;
        const arg = std.mem.trim(u8, raw, " \t");
        var arena = std.heap.ArenaAllocator.init(m.scratch);
        defer arena.deinit();
        const list = if (arg.len != 0 and arg[0] == '<') blk: {
            const script = std.mem.trimStart(u8, arg[1..], " \t");
            if (script.len == 0) return error.Blank;
            const result = try m.shell.capture(m.io, arena.allocator(), if (m.current) |e| e.name else "", script, null);
            try m.message("{s}!\n", .{result.diagnostics});
            if (!result.success) return;
            break :blk result.out;
        } else arg;
        var names = std.mem.tokenizeAny(u8, list, " \t\r\n");
        var selected: ?*Editor = if (list.len != 0) null else switch (op) {
            'D' => return error.Newline,
            'B' => try m.create(""),
            'b' => m.find(""),
            else => unreachable,
        };
        while (names.next()) |word| {
            const name = try m.fileLabel(word);
            switch (op) {
                'D' => if (m.find(name)) |e| {
                    if (!try m.remove(e)) break;
                } else try m.message("?warning: no such file `{s}'\n", .{name}),
                'B' => selected = m.find(name) orelse try m.create(try m.a.dupe(u8, name)),
                'b' => if (m.find(name)) |e| {
                    selected = e;
                    break;
                },
                else => unreachable,
            }
        }
        if (op == 'D') return;
        const target = selected orelse {
            if (op == 'B') return error.Blank;
            return m.message("?not in menu: \"{s}\"\n", .{list});
        };
        m.current = target;
        if (!target.loaded) return m.load(target);
        // readflist consumes the entire list for B. filename prints the
        // empty remainder when the last file is already loaded.
        if (op == 'B') target.message("{c}-. \n", .{@as(u8, if (target.modified) '\'' else ' ')}) else m.display(target);
    }
    fn fileAddress(m: *Menu, p: *Parser) !*Editor {
        var filter = try m.regex(p, "\"");
        defer filter.deinit();
        var found: ?*Editor = null;
        for (m.files.items) |e| if (try m.matches(e, &filter)) {
            if (found != null) {
                if (e.acme_edit) return e.acmeError("too many files match \"{s}\"", .{m.last_pattern});
                return error.ManyFiles;
            }
            found = e;
        };
        const target = found orelse {
            if (m.current) |e| if (e.acme_edit) return e.acmeError("no file matches \"{s}\"", .{m.last_pattern});
            return error.FileSearch;
        };
        m.load(target);
        return target;
    }
    fn fileLoop(m: *Menu, group: *ChangeGroup, op: u8, p: *Parser, has_pattern: bool) !void {
        if (group.file_loop) return error.NestedFileLoop;
        group.file_loop = true;
        defer group.file_loop = false;
        const acme = if (m.current) |e| e.acme_edit else false;
        var filter = if (op == 'Y' or has_pattern) m.regex(p, p.delimiter(acme)) catch |err| switch (err) {
            error.InvalidPattern, error.TooManyGroups => {
                if (acme) return m.current.?.acmeError("bad regexp in file match", .{});
                return err;
            },
            else => return err,
        } else null;
        defer if (filter) |*r| r.deinit();
        p.skip();
        const loop_pattern = m.last_pattern;
        for (m.files.items) |e| {
            if (e.acme_edit and filter == null and e.name.len == 0) continue;
            if (filter) |*r| if ((try m.matches(e, r)) != (op == 'X')) continue;
            m.load(e);
            // Every target executes the same parsed command, even if
            // the previous target's substitution set another pattern.
            if (acme) m.last_pattern = loop_pattern;
            try group.run(e, if (p.s.len == 0) "f" else p.s);
        }
    }
    fn command(m: *Menu, raw: Str) !void {
        m.serial += 1;
        defer m.sortRenamed();
        const line = std.mem.trimStart(u8, raw, " \t");
        if (line.len == 0) {
            const e = m.current orelse return error.NoFile;
            // A newline first expands a partial selection to the containing
            // lines. Only an already complete selection advances a line.
            const dot = e.dot;
            const first = lineStart(e.text, dot.start);
            const last = lineSuffixEnd(e.text, dot.end);
            if (first == dot.start and last == dot.end) return e.command("+p");
            e.dot = span(first, last);
            return e.out.writeAll(e.text[first..last]);
        }
        if (std.mem.startsWith(u8, line, "cd")) {
            if (line.len > 2 and !std.ascii.isWhitespace(line[2])) return error.Blank;
            return m.changeDir(std.mem.trim(u8, line[2..], " \t"));
        }
        const op = line[0];
        const arg = std.mem.trim(u8, line[1..], " \t");
        switch (op) {
            'n' => {
                if (arg.len != 0) return error.Newline;
                for (m.files.items) |e| m.display(e);
            },
            'b', 'B', 'D' => try m.fileList(op, line[1..]),
            'X', 'Y' => {
                var p = Parser{ .s = std.mem.trimStart(u8, line[1..], " \t") };
                var group = ChangeGroup{ .a = m.scratch };
                defer group.deinit();
                try m.fileLoop(&group, op, &p, line.len > 1 and !std.ascii.isWhitespace(line[1]));
                try group.commit();
            },
            else => try (m.current orelse return error.NoFile).command(line),
        }
    }
};
fn commandError(err: anyerror) Str {
    return switch (err) {
        error.Substitution => "substitution",
        error.NoPattern => "pattern",
        error.UnmatchedBrace => "unmatched `}'",
        error.PatternExpected => "pattern expected",
        error.Newline => "newline expected",
        error.Address => "address range",
        error.NoAddress => "command takes no address",
        error.Order => "addresses out of order",
        error.Sequence => "changes not in sequence",
        error.NestedFileLoop => "can't nest X or Y",
        error.Overlap => "addresses overlap",
        error.MissingAddress => "address",
        error.Search => "search",
        error.NoFile => "no current file",
        error.Blank => "blank expected",
        error.ManyFiles => "non-unique match for \"\"",
        error.FileSearch => "file search",
        error.NoName => "no file name",
        error.Command => "command",
        else => @errorName(err),
    };
}
fn usage() u8 {
    std.debug.print("usage: ssam [-n] [-e script] [-f sfile] [ file ... ]\n", .{});
    return 1;
}
pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer, stream: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = argv;
    var print = stream;
    var expression: ?Str = null;
    var script = Io.Writer.Allocating.init(a);
    if (stream) {
        while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
            const flag = args[0];
            args = args[1..];
            if (std.mem.eql(u8, flag, "--")) break;
            if (std.mem.eql(u8, flag, "-n")) {
                print = false;
                continue;
            }
            if (flag[1] != 'e' and flag[1] != 'f') return usage();
            const value: Str = if (flag.len > 2) flag[2..] else blk: {
                if (args.len == 0) return usage();
                const value = args[0];
                args = args[1..];
                break :blk value;
            };
            if (flag[1] == 'e') expression = value else try script.writer.writeAll(try Io.Dir.cwd().readFileAlloc(io, value, a, .unlimited));
        }
        if (expression == null and script.written().len == 0) {
            if (args.len == 0) return usage();
            expression = args[0];
            args = args[1..];
        }
        if (expression) |expr| try script.writer.print("{s}\n", .{expr});
    } else {
        if (args.len == 0 or !std.mem.eql(u8, args[0], "-d")) {
            std.debug.print("sam: graphical terminal unavailable\n", .{});
            return 1;
        }
        args = args[1..];
    }
    var input = Io.Writer.Allocating.init(a);
    var buf: [8192]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buf);
    if (stream and args.len == 0) _ = try reader.interface.streamRemaining(&input.writer);
    var menu = Menu{ .shell = .{ .env = env }, .a = a, .io = io, .scratch = gpa, .out = out };
    if (stream) {
        for (args) |file| try input.writer.writeAll(try Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited));
    } else {
        menu.shell.dir = try std.process.currentPathAlloc(io, a);
        for (args) |file| _ = try menu.add(file);
        if (args.len == 0) _ = try menu.add("");
        menu.current = menu.files.items[0];
        menu.load(menu.current.?);
    }
    var e = Editor{ .shell = &menu.shell, .io = io, .a = a, .out = out, .text = input.written(), .dot = span(0, input.written().len), .scratch = gpa };
    var source = Io.Reader.fixed(script.written());
    const commands = if (stream) &source else &reader.interface;
    while (try readCommand(a, commands, 0)) |raw| {
        const line = if (stream and raw.len == 0) @as(Str, "+p") else raw;
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "q")) {
            if (stream or menu.canQuit()) break;
            std.debug.print("?changed files\n", .{});
            continue;
        }
        (if (stream) e.command(line) else menu.command(line)) catch |err| {
            if (!stream and err != error.Reported) std.debug.print("?{s}\n", .{commandError(err)});
            continue;
        };
        try out.flush();
    }
    if (!stream and !menu.canQuit()) std.debug.print("?changed files\n", .{});
    if (print) try out.writeAll(e.text);
    return 0;
}

test "sam nested changes use the original coordinates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var e = Editor{ .a = a, .out = &out.writer, .text = "ax\ny\nax\n", .dot = span(0, 0) };
    try e.command(",x g/x/s/(a)x/\\1long/");
    try std.testing.expectEqualStrings("along\ny\nalong\n", e.text);
    try e.command("u");
    try std.testing.expectEqualStrings("ax\ny\nax\n", e.text);
}

/// Extract top-level I/O only for an explicit editor prompt. The caller
/// retains control of file identity, overwrite checks and child processes.
pub fn editorIO(arena: Alloc, scratch: Alloc, text: Str, dot: Range, script: Str, pattern: *Str) !?struct { where: Range, command: Str } {
    if (std.mem.indexOfAny(u8, script, "<>|erw") == null) return null;
    if (dot.start > dot.end or dot.end > text.len) return error.Address;
    var unused = Io.Writer.fixed(&.{});
    var e = Editor{ .acme_edit = true, .a = arena, .scratch = scratch, .text = text, .dot = dot, .out = &unused };
    e.last = pattern.*;
    errdefer pattern.* = e.last;
    var p = Parser{ .s = script };
    p.skip();
    // A quoted right endpoint needs the full document menu, even if
    // it ultimately names this window. Reparse in editAcme without
    // committing this preliminary pass's dot or pattern.
    const address = e.address(&p, dot) catch |err| switch (err) {
        error.AcmeFileAddress => return null,
        else => return err,
    };
    p.skip();
    const where = switch (p.peek()) {
        '<', '>', '|', 'r' => address orelse dot,
        'w' => address orelse span(0, text.len),
        'e' => if (address != null) return error.NoAddress else span(0, text.len),
        else => return null,
    };
    pattern.* = e.last;
    return .{ .where = where, .command = p.s };
}

// The local Acme command dispatcher executes these ranges only after the
// entire expression succeeds. Each offset refers to the original buffer.
pub const AcmeNested = struct {
    pub const Filter = struct { where: Range, command: Str, op: u8, output_end: usize = 0 };
    fn append(plan: *AcmeNested, a: Alloc, op: u8, where: Range, operand: Str) !void {
        if (plan.op == 'e' or (op == 'e' and plan.ranges.items.len != 0)) return error.MixedCommands;
        try plan.ranges.append(a, .{ .op = op, .where = where, .command = operand });
    }
    pub fn hasShell(plan: AcmeNested) bool {
        return plan.op == '<' or plan.op == '>' or plan.op == '|';
    }
    pub fn unordered(ops: []const Filter) bool {
        var end: usize = 0;
        for (ops) |item| {
            if (item.op == '>' or item.op == 'w') continue;
            if (item.where.start < end) return true;
            end = item.where.end;
        }
        return false;
    }
    op: u8 = 0,
    arg: Str = "",
    ranges: std.ArrayList(Filter) = .empty,
};

/// Consume external results in command order. Ordered replacements can
/// stream directly, while overlapping ones need the original rune addresses.
pub const AcmeLog = struct {
    arena: Alloc,
    original: Str,
    out: Io.Writer.Allocating,
    pos: usize,
    dot: Range = span(0, 0),
    reverse: bool,
    changes: std.ArrayList(Change) = .empty,

    pub fn init(a: Alloc, original: Str, start: usize, ops: []const AcmeNested.Filter) AcmeLog {
        return .{ .arena = a, .original = original, .out = .init(a), .pos = start, .reverse = AcmeNested.unordered(ops) };
    }
    pub fn replace(log: *AcmeLog, r: Range, prefix: Str, bytes: Str) !void {
        if (log.reverse) {
            const text = try std.mem.concat(log.arena, u8, &.{ prefix, bytes });
            try log.changes.append(log.arena, .{ .range = r, .text = text });
            return;
        }
        try log.out.writer.writeAll(log.original[log.pos..r.start]);
        const start = log.out.written().len;
        try log.out.writer.writeAll(prefix);
        try log.out.writer.writeAll(bytes);
        log.dot = span(start, log.out.written().len);
        log.pos = r.end;
    }
    pub fn finish(log: *AcmeLog, end: usize) !Str {
        if (log.reverse) {
            var e = Editor{ .a = log.arena, .out = &log.out.writer, .text = log.original, .changes = log.changes, .dot = log.dot };
            const result = try e.applyUnordered();
            log.dot = e.dot;
            return result;
        }
        try log.out.writer.writeAll(log.original[log.pos..end]);
        return log.out.written();
    }
};

pub const AcmeFile = struct {
    views: usize = 1,
    nested: AcmeNested = .{},
    name: Str,
    text: Str,
    dot: Range,
    dirty: bool,
};

/// Stage changes against existing Acme documents only. The editor owns
/// file operations and processes. No Editor here has an IO or shell handle.
pub fn editAcme(io: Io, arena: Alloc, scratch: Alloc, files: []AcmeFile, script: Str, pattern: *Str, local: bool, output: *Io.Writer.Allocating) !void {
    const env = std.process.Environ.Map.init(arena);
    var menu = Menu{ .a = arena, .scratch = scratch, .io = io, .out = &output.writer, .shell = .{ .env = &env, .graphical = true }, .last_pattern = pattern.* };
    // Acme getregexp records lastpat before trying the match.
    defer pattern.* = menu.last_pattern;
    if (files.len == 0) return error.NoFile;
    const editors = try arena.alloc(Editor, files.len);
    for (files, editors) |f, *e| {
        if (f.dot.start > f.dot.end or f.dot.end > f.text.len) return error.Address;
        e.* = .{ .a = arena, .scratch = scratch, .out = &output.writer, .name = f.name, .text = f.text, .dot = f.dot, .modified = f.dirty, .acme_views = f.views, .loaded = true, .owner = &menu, .acme_edit = true, .allow_marks = false };
        try menu.files.append(arena, e);
    }
    if (local) {
        for (files, editors) |*f, *e| e.nested = &f.nested;
    }
    menu.current = &editors[0];
    // Acme accumulates one edit log across all the top-level commands.
    // Each command sees the previous selection on the original text.
    var group = ChangeGroup{ .a = scratch };
    defer group.deinit();
    var reader = Io.Reader.fixed(script);
    while (true) {
        var patterns = AcmePatterns{ .last = menu.last_pattern };
        const cmd = try readCommandFrom(arena, &reader, 0, &patterns, null) orelse break;
        // getregexp records the final pattern of this parsed command
        // even when a condition skips it or evaluation fails earlier.
        defer menu.last_pattern = patterns.last;
        const current = menu.current.?;
        const before = output.written().len;
        group.run(current, cmd) catch |err| {
            // Acme parses a whole group before running it. A syntax error
            // cancels its output, while earlier commands remain visible.
            switch (err) {
                error.AcmeSyntax, error.BadAddress, error.NoAddress, error.NoPattern, error.PatternExpected => {
                    // parsecmd would stop at the offending member.
                    patterns.last = menu.last_pattern;
                    output.shrinkRetainingCapacity(before);
                },
                else => {},
            }
            if (err != error.AcmeSyntax and err != error.AcmeDiagnostic) return err;
            // The host executes deferred file operations only on success.
            for (files) |*file| file.nested = .{};
            return output.writer.writeAll(menu.acme_error.?);
        };
        for (files) |file| if (file.nested.op != 0) {
            var renamed = false;
            for (files, editors) |*f, *e| {
                if (f.nested.op != 0) try e.flushChanges(&f.nested);
                if (e.acme_renamed) {
                    if (f.nested.op != 'r') return error.MixedCommands;
                    renamed = true;
                }
                if (e.changes.items.len != 0 or e.revision != 0 or !std.mem.eql(u8, f.text, e.text)) return error.MixedCommands;
            }
            // A rename must precede every read in its file. Do not mix
            // staged names with deferred writes, reloads or processes.
            if (renamed) for (files) |f| {
                for (f.nested.ranges.items) |op| if (op.op != 'r') return error.MixedCommands;
            };
            if (reader.bufferedLen() != 0) return error.MixedCommands;
            break;
        };
    }
    try group.commit();
    for (files, editors) |*f, *e| {
        if (!e.unordered and AcmeNested.unordered(f.nested.ranges.items))
            try menu.warnSequence();
        f.name = e.name;
        f.text = e.text;
        f.dot = e.dot;
    }
}

/// Execute a single sam command on the caller's text. The result borrows
/// either the input or the supplied arena. No file or process I/O is attached.
pub fn editBuffer(arena: Alloc, scratch: Alloc, text: Str, dot: Range, script: Str) !struct { text: Str, dot: Range, output: Str } {
    if (dot.start > dot.end or dot.end > text.len) return error.Address;
    var output = Io.Writer.Allocating.init(arena);
    var e = Editor{ .a = arena, .scratch = scratch, .text = text, .dot = dot, .out = &output.writer };
    try e.command(script);
    return .{ .text = e.text, .dot = e.dot, .output = output.written() };
}

/// Resolve an Acme or sam address against an existing UTF-8 buffer.
/// The input selection and returned range are byte offsets.
pub fn resolveAddress(gpa: Alloc, text: Str, dot: Range, expression: Str) !Range {
    return resolveAddressWithin(gpa, text, dot, expression, null);
}

// Acme's addr.c has different numeric rules from sam's command language.
// Work in byte offsets, crossing UTF-8 boundaries only for rune addresses.
fn acmeNumber(text: Str, d: Range, count: usize, dir: u8, chars: bool) !Range {
    if (chars) {
        var pos: usize = switch (dir) {
            '+' => d.end,
            '-' => if (d.start == 0 and count != 0) text.len else d.start,
            else => 0,
        };
        for (0..count) |_| {
            if (dir == '-') {
                if (pos == 0) return error.Address;
                pos = back(text, pos);
            } else {
                if (pos == text.len) return error.Address;
                pos = next(text, pos);
            }
        }
        return span(pos, pos);
    }
    var n = count;
    if (dir == '-') {
        var start = if (d.start == text.len) d.start else lineStart(text, d.start);
        var end = start;
        while (n > 0 and start > 0) : (start -= 1) {
            if (text[start - 1] == '\n') {
                n -= 1;
                end = start;
            }
        }
        if (n > 1) return error.Address;
        return span(lineStart(text, start), end);
    }
    var start = if (dir == '+') lineSuffixEnd(text, d.end) else 0;
    // The line immediately after the last line is an empty range at EOF,
    // even when the last line has no terminating newline.
    while (n > 1) : (n -= 1) {
        if (start == text.len) return error.Address;
        start = endLine(text, start);
    }
    return span(start, if (n == 0) start else endLine(text, start));
}

fn acmeSimple(e: *Editor, p: *Parser, dot: Range) !?Range {
    const initial = p.s.len;
    var d = dot;
    var dir: u8 = 0;
    var sign = false;
    while (p.s.len != 0) {
        switch (p.peek()) {
            '.', '$' => {
                if (p.s.len != initial) break;
                if (p.take() == '$') d = span(e.text.len, e.text.len);
                if (p.s.len != 0) dir = '+';
            },
            '+', '-' => {
                const op = p.take();
                if (sign and p.peek() != '#' and p.peek() != '/' and p.peek() != '?')
                    d = try acmeNumber(e.text, d, 1, dir, false);
                dir = op;
                sign = true;
                continue;
            },
            '#', '0'...'9' => {
                const chars = p.peek() == '#';
                if (chars) {
                    _ = p.take();
                    if (!std.ascii.isDigit(p.peek())) return error.BadAddress;
                }
                const count = p.num(0) catch return error.Address;
                d = try acmeNumber(e.text, d, count, dir, chars);
                dir = 0;
            },
            '/', '?' => {
                d = try e.searchAddress(p, d, dir == '-' and p.peek() == '/');
                dir = 0;
            },
            else => break,
        }
        sign = false;
    }
    if (p.s.len == initial) return null;
    if (p.s.len == 0 and dir != 0) d = try acmeNumber(e.text, d, 1, dir, false);
    return d;
}

// The Acme addr file takes the entire write literally. Unlike a sam
// command it can contain several separators. Keep the outermost start
// and the last end, updating the relative base at each semicolon.
pub fn resolveAddrWrite(gpa: Alloc, text: Str, dot: Range, expression: Str, limit: ?Range) !Range {
    return resolveAcmeAddress(gpa, text, dot, expression, limit, true);
}

// Button 3 accepts the address prefix in a selected diagnostic.
pub fn resolveLookAddress(gpa: Alloc, text: Str, dot: Range, expression: Str) !Range {
    return resolveAcmeAddress(gpa, text, dot, std.mem.trim(u8, expression, " \t\r\n"), null, false);
}

fn resolveAcmeAddress(gpa: Alloc, text: Str, dot: Range, expression: Str, limit: ?Range, strict: bool) !Range {
    if (expression.len == 0) return dot;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var unused = Io.Writer.fixed(&.{});
    var e = Editor{ .a = arena.allocator(), .scratch = gpa, .text = text, .dot = dot, .limit = limit, .acme_address = true, .out = &unused };
    var p = Parser{ .s = expression };
    var base = dot;
    var start: ?usize = null;
    while (true) {
        const part = try acmeSimple(&e, &p, base);
        if (p.s.len == 0 or (!strict and p.peek() != ',' and p.peek() != ';')) {
            const end = if (part) |r| r.end else text.len;
            const begin = start orelse if (part) |r| r.start else return error.BadAddress;
            if (begin > end) return if (strict) error.Address else error.Order;
            return span(begin, end);
        }
        const sep = p.take();
        if (sep != ',' and sep != ';') return error.BadAddress;
        if (start == null) start = if (part) |r| r.start else 0;
        if (sep == ';') base = part orelse base;
    }
}

test "Acme addr writes preserve spaces in regexes and reject trailing command text" {
    const t = std.testing;
    const body = "a b\nc\nd\n";
    const dot = span(1, 2);
    try t.expectEqual(dot, try resolveAddrWrite(t.allocator, body, dot, "", null));
    try t.expectEqual(span(0, 8), try resolveAddrWrite(t.allocator, body, dot, "1,2,3", null));
    try t.expectEqual(span(0, 3), try resolveAddrWrite(t.allocator, body, dot, "/a b/", null));
    for ([_]Str{ "1\n", "1 ", " 1", "bad" }) |expr| try t.expectError(error.BadAddress, resolveAddrWrite(t.allocator, body, dot, expr, null));
}

pub fn resolveAddressWithin(gpa: Alloc, text: Str, dot: Range, expression: Str, limit: ?Range) !Range {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var unused = Io.Writer.fixed(&.{});
    var e = Editor{ .a = arena.allocator(), .scratch = gpa, .text = text, .dot = dot, .limit = limit, .acme_address = true, .out = &unused };
    var p = Parser{ .s = std.mem.trim(u8, expression, " \t\r\n") };
    const result = try e.address(&p, dot) orelse return error.Address;
    p.skip();
    if (p.s.len != 0) return error.Address;
    return result;
}

// In-process sam terminal. The command and file panes use the same Editor
// objects as sam -d. Consecutive typed characters form a single undo record.
const Terminal = struct {
    const Frame = @import("frame.zig").Frame;
    const Font = @import("font.zig").Font;
    const Image = @import("memdraw.zig").Image;
    const draw = @import("draw.zig");
    const X = @import("window.zig").Window;
    const top = 124;
    fn rows(t: *Terminal) usize {
        return @intCast(@max(1, @divTrunc(t.image.r.max.y - top, t.font.height)));
    }
    fn resize(t: *Terminal, w: u16, h: u16) !void {
        const image = try Image.init(t.menu.scratch, draw.Rect(0, 0, w, h), draw.XRGB32);
        t.image.deinit();
        t.image = image;
        t.popup = null;
        if (t.menu.current) |e| try t.reveal(e);
    }
    menu: *Menu,
    font: *Font,
    image: Image,
    log: *Io.Writer.Allocating,
    line: std.ArrayList(u8) = .empty,
    caret: usize = 0,
    pending: std.ArrayList(u8) = .empty,
    groups: usize = 0,
    input_text: bool = false,
    typing: ?std.ArrayList(u8) = null,
    command_focus: bool = true,
    clip: @import("clipboard.zig") = .{},
    // A Windows close needs consecutive confirmation even after inspection.
    warned: bool = false,
    origin: usize = 0,
    anchor: ?usize = null,
    buttons: u32 = 0,
    popup: ?@import("viewmenu.zig").Menu = null,
    labels: std.ArrayList(Str) = .empty,
    close_warning: ?*Editor = null,
    chord: bool = false,

    fn body(t: *Terminal, e: *Editor) !Frame {
        var f = try Frame.init(t.menu.scratch, t.font, draw.Rect(14, top, @max(14, t.image.r.max.x), @max(top, t.image.r.max.y)));
        errdefer f.deinit();
        f.join_crlf = true;
        t.origin = @min(t.origin, e.text.len);
        const rest = e.text[t.origin..];
        const columns: usize = @intCast(@max(1, @divTrunc(t.image.r.max.x, try t.font.runeWidth('0'))));
        const bytes = rest[0..offset(rest, columns * t.rows() + 1)];
        try f.insert(0, bytes);
        f.select(runeCount(bytes[0..@min(bytes.len, e.dot.start -| t.origin)]), runeCount(bytes[0..@min(bytes.len, e.dot.end -| t.origin)]));
        return f;
    }
    fn commandView(t: *Terminal) !Frame {
        const a = t.menu.scratch;
        const width = @max(4, t.image.r.max.x);
        var f = try Frame.init(a, t.font, draw.Rect(4, 1, width, 106));
        errdefer f.deinit();
        const cols: usize = @intCast(@max(1, @divTrunc(width - 4, @max(1, try t.font.runeWidth('0')))));
        // Bound layout work to a screenful, including wrapped commands with
        // no newlines. Walk backward by whole runes from the insertion point.
        const limit = f.maxlines * cols;
        var left = t.caret;
        var remaining = limit;
        while (left != 0 and remaining != 0) : (remaining -= 1) left = back(t.line.items, left);
        const log = t.log.written();
        var start = log.len;
        var lines: usize = 0;
        while (start != 0 and remaining != 0) : (remaining -= 1) {
            start = back(log, start);
            if (log[start] == '\n') lines += 1;
            if (lines >= f.maxlines) {
                start += 1;
                break;
            }
        }
        const rest = t.line.items[t.caret..];
        const tail = rest[0..offset(rest, limit)];
        while (true) {
            f.clear();
            if (start < log.len) try f.insert(0, log[start..]);
            if (left < t.caret) try f.insert(f.count(), t.line.items[left..t.caret]);
            if (!f.full) {
                const at = f.count();
                if (tail.len != 0) try f.insert(at, tail);
                f.select(at, at);
                if (draw.ptinrect(f.pointOfChar(at), f.r)) break;
            }
            if (start == log.len and left == t.caret) break;
            const skip = @max(1, f.charOfPoint(draw.Pt(f.r.min.x, f.r.min.y + t.font.height)));
            if (start != log.len) {
                const n = offset(log[start..], skip);
                start += n;
            } else left += offset(t.line.items[left..t.caret], skip);
        }
        return f;
    }
    fn paint(t: *Terminal) !void {
        const a = t.menu.scratch;
        t.image.fill(0x555555ff);
        const width = @max(4, t.image.r.max.x);
        const height: usize = @intCast(t.image.r.max.y);
        var cmd = try t.commandView();
        defer cmd.deinit();
        try cmd.redraw(t.image, .{ .back = 0xeaffffff }, t.command_focus);
        var label = try Frame.init(a, t.font, draw.Rect(4, 107, width, 123));
        defer label.deinit();
        if (t.menu.current) |e| {
            try label.insert(0, if (e.modified) "'-. " else " -. ");
            try label.insert(label.count(), e.name);
            var f = try t.body(e);
            defer f.deinit();
            try f.redraw(t.image, .{ .back = 0xffffeaff, .high = 0xeeee9eff }, !t.command_focus and e.dot.start >= t.origin and e.dot.start <= t.origin + offset(e.text[t.origin..], f.count()));
            const len = @max(1, e.text.len);
            const scale = height -| top;
            const y0 = @min(height, top + scale * t.origin / len);
            const y1 = @min(height, @max(y0 + 2, top + scale * (t.origin + offset(e.text[t.origin..], f.count())) / len));
            for (y0..y1) |y| for (1..@max(1, @min(12, @as(usize, @intCast(t.image.r.max.x))))) |x| t.image.put(draw.Pt(@intCast(x), @intCast(y)), 0xffffff);
        } else try label.insert(0, "no current file");
        try label.redraw(t.image, .{ .back = 0x9999ccff }, false);
        if (t.popup) |popup| try popup.draw(t.image, t.font, 0);
    }
    fn cancelInput(t: *Terminal) void {
        t.groups = 0;
        t.input_text = false;
        t.pending.clearRetainingCapacity();
        t.line.clearRetainingCapacity();
        t.caret = 0;
    }
    fn collect(t: *Terminal) !?Str {
        const line = t.line.items;
        const a = t.menu.a;
        try t.log.writer.print("{s}\n", .{line});
        if (t.input_text) {
            if (std.mem.eql(u8, line, ".")) t.input_text = false;
        } else if (t.groups != 0 and std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "}")) {
            t.groups -= 1;
        } else switch (try continuation(a, line)) {
            .done, .close => {},
            .group => {
                if (t.groups == 64) return error.Nesting;
                t.groups += 1;
            },
            .text => t.input_text = true,
        }
        if (t.pending.items.len == 0 and t.groups == 0 and !t.input_text) return try a.dupe(u8, line);
        try t.pending.appendSlice(a, line);
        try t.pending.append(a, '\n');
        if (t.input_text or t.groups != 0) return null;
        defer t.pending.clearRetainingCapacity();
        var input = Io.Reader.fixed(t.pending.items);
        return try readCommand(a, &input, 0);
    }
    fn execute(t: *Terminal) !bool {
        t.typing = null;
        defer {
            t.line.clearRetainingCapacity();
            t.caret = 0;
        }
        const script = (t.collect() catch |err| {
            t.cancelInput();
            try t.log.writer.print("?{s}\n", .{commandError(err)});
            return true;
        }) orelse return true;
        if (std.mem.eql(u8, std.mem.trim(u8, script, " \t"), "q")) {
            if (t.menu.canQuit()) return false;
            t.warned = true;
            try t.log.writer.writeAll("?changed files\n");
            return true;
        }
        t.warned = false;
        const old = t.menu.current;
        t.menu.command(script) catch |err| {
            if (err != error.Reported) try t.log.writer.print("?{s}\n", .{commandError(err)});
        };
        if (old != t.menu.current) t.origin = 0;
        if (t.menu.current) |e| try t.reveal(e);
        return true;
    }
    fn reveal(t: *Terminal, e: *Editor) !void {
        if (e.dot.start < t.origin) t.origin = e.dot.start;
        var f = try t.body(e);
        defer f.deinit();
        if (e.dot.start >= t.origin + offset(e.text[t.origin..], f.count()) and f.full) {
            t.origin = e.dot.start;
            const context = t.rows() / 2;
            const columns: usize = @intCast(@max(1, @divTrunc(t.image.r.max.x - 14, try t.font.runeWidth('0'))));
            var lines: usize = 0;
            var chars: usize = 0;
            while (t.origin != 0 and lines < context and chars < columns * context) : (chars += 1) {
                t.origin = back(e.text, t.origin);
                if (e.text[t.origin] == '\n') lines += 1;
            }
            var check = try t.body(e);
            defer check.deinit();
            if (check.full and check.p0 == check.count()) t.origin = e.dot.start;
        }
    }
    fn replace(t: *Terminal, e: *Editor, d: Range, bytes: Str) !void {
        if (d.start == d.end and bytes.len == 0) return;
        if (t.typing == null) {
            var copy: std.ArrayList(u8) = .empty;
            try copy.appendSlice(e.a, e.text);
            t.menu.serial += 1;
            try e.checkpoint(e.dot);
            t.typing = copy;
        }
        try t.typing.?.replaceRange(e.a, d.start, d.end - d.start, bytes);
        e.text = t.typing.?.items;
        const pos = d.start + bytes.len;
        e.dot = span(pos, pos);
        for ([_]*usize{ &e.mark.start, &e.mark.end }) |p| {
            if (p.* >= d.start) p.* = pos + (p.* -| d.end);
        }
        if (t.origin > d.start) t.origin = d.start;
        t.menu.quit_warned = false;
        t.warned = false;
    }
    fn vertical(text: Str, pos: usize, down: bool) usize {
        const start = lineStart(text, pos);
        const column = runeCount(text[start..pos]);
        const target = if (down) endLine(text, pos) else if (start == 0) return 0 else lineStart(text, start - 1);
        const line = std.mem.trimEnd(u8, text[target..endLine(text, target)], "\r\n");
        return target + offset(line, column);
    }
    fn previous(text: Str, pos: usize) usize {
        return if (std.mem.endsWith(u8, text[0..pos], "\r\n")) pos - 2 else back(text, pos);
    }
    fn forward(text: Str, pos: usize) usize {
        return if (std.mem.startsWith(u8, text[pos..], "\r\n")) pos + 2 else @min(text.len, next(text, pos));
    }
    fn insert(t: *Terminal, e: *Editor, bytes: Str) !void {
        if (std.mem.findScalar(u8, bytes, '\n') == null) return t.replace(e, e.dot, bytes);
        const newline = std.mem.findScalar(u8, e.text, '\n') orelse 0;
        if (newline == 0 or e.text[newline - 1] != '\r') return t.replace(e, e.dot, bytes);
        var converted: std.ArrayList(u8) = .empty;
        defer converted.deinit(t.menu.scratch);
        for (bytes, 0..) |c, i| {
            if (c == '\n' and (i == 0 or bytes[i - 1] != '\r')) try converted.append(t.menu.scratch, '\r');
            try converted.append(t.menu.scratch, c);
        }
        try t.replace(e, e.dot, converted.items);
    }
    fn key(t: *Terminal, k: u32) !bool {
        const kb = @import("keyboard.zig");
        if (t.popup != null) {
            if (k == kb.Kesc) t.popup = null;
            return true;
        }
        t.close_warning = null;
        if (k == kb.Kesc) {
            t.command_focus = !t.command_focus;
            t.typing = null;
            return true;
        }
        var buf: [4]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        if (k == 9 or k == 10 or (k >= 32 and k < 127) or (k >= 0xa0 and k < 0xf000) or (k >= 0xf200 and k <= 0x10ffff)) {
            try @import("utf.zig").write(&w, @intCast(k));
        }
        if (t.command_focus) {
            switch (k) {
                10, 13 => return t.execute(),
                7 => t.cancelInput(),
                21 => {
                    t.line.clearRetainingCapacity();
                    t.caret = 0;
                },
                kb.Kleft => t.caret = back(t.line.items, t.caret),
                kb.Kright => t.caret = forward(t.line.items, t.caret),
                kb.Khome => t.caret = 0,
                kb.Kend => t.caret = t.line.items.len,
                kb.Kbs, kb.Kdel => {
                    const begin = back(t.line.items, t.caret);
                    t.line.replaceRangeAssumeCapacity(begin, t.caret - begin, "");
                    t.caret = begin;
                },
                else => if (w.buffered().len != 0) {
                    try t.line.insertSlice(t.menu.a, t.caret, w.buffered());
                    t.caret += w.buffered().len;
                },
            }
            return true;
        }
        const e = t.menu.current orelse return true;
        const text = e.text;
        var d = e.dot;
        if (w.buffered().len != 0) {
            try t.insert(e, w.buffered());
        } else switch (k) {
            kb.Kbs, kb.Kdel => {
                if (d.start == d.end) {
                    if (k == kb.Kbs) d.start = previous(text, d.start) else d.end = forward(text, d.end);
                }
                try t.replace(e, d, "");
            },
            1, kb.Kcmd + 'a' => {
                t.typing = null;
                e.dot = span(0, text.len);
            },
            3, 24, kb.Kcmd + 'c', kb.Kcmd + 'x' => {
                if (d.start == d.end) return true;
                t.typing = null;
                t.clip.write(t.menu.scratch, text[d.start..d.end]) catch return true;
                if (k == 24 or k == kb.Kcmd + 'x') try t.replace(e, d, "");
                t.typing = null;
            },
            22, kb.Kcmd + 'v' => {
                const data = t.clip.read(t.menu.scratch) catch return true;
                t.typing = null;
                if (data.len != 0) try t.insert(e, data);
                t.typing = null;
            },
            26, kb.Kcmd + 'z', 25, kb.Kcmd + 'y', 19, kb.Kcmd + 's' => {
                t.typing = null;
                t.menu.command(if (k == 26 or k == kb.Kcmd + 'z') "u" else if (k == 25 or k == kb.Kcmd + 'y') "u-1" else "w") catch |err| try t.log.writer.print("?{s}\n", .{commandError(err)});
            },
            kb.Kpgup, kb.Kpgdown => {
                t.typing = null;
                for (0..t.rows()) |_| t.origin = if (k == kb.Kpgdown) endLine(text, t.origin) else lineStart(text, t.origin -| 1);
                return true;
            },
            kb.Kleft, kb.Kright, kb.Khome, kb.Kend, kb.Kup, kb.Kdown => {
                t.typing = null;
                const pos = switch (k) {
                    kb.Kleft => if (d.start != d.end) d.start else previous(text, d.start),
                    kb.Kright => if (d.start != d.end) d.end else forward(text, d.end),
                    kb.Khome => @as(usize, 0),
                    kb.Kend => text.len,
                    else => vertical(text, d.start, k == kb.Kdown),
                };
                e.dot = span(pos, pos);
            },
            else => return true,
        }
        try t.reveal(e);
        return true;
    }
    const edits = [_]Str{ "cut", "paste", "snarf", "look", "undo", "redo" };
    const files = [_]Str{ "new", "close", "write" };
    fn openLocation(t: *Terminal, location: Str) !void {
        const m = t.menu;
        var file = location;
        var addr: Str = "";
        if (std.mem.cutScalarLast(u8, location, ':')) |parts| {
            if (parts[1].len != 0 and std.ascii.isDigit(parts[1][0])) {
                file = parts[0];
                addr = parts[1];
            }
        }
        const e = try m.add(file);
        if (m.current != e) t.origin = 0;
        m.current = e;
        m.load(e);
        if (addr.len != 0) {
            e.dot = resolveAddress(m.scratch, e.text, e.dot, addr) catch |err| blk: {
                try m.message("?{s}\n", .{@errorName(err)});
                break :blk e.dot;
            };
        }
        t.command_focus = false;
        t.typing = null;
        t.popup = null;
        t.anchor = null;
        t.menu.quit_warned = false;
        t.warned = false;
        t.close_warning = null;
        try t.reveal(e);
    }
    fn openMenu(t: *Terminal, p: draw.Point, button: u32) !void {
        t.labels.clearRetainingCapacity();
        const a = t.menu.scratch;
        if (button == 2) try t.labels.appendSlice(a, &edits) else {
            try t.labels.appendSlice(a, &files);
            for (t.menu.files.items) |e| {
                try t.labels.append(a, if (e.name.len == 0) "(unnamed)" else e.name);
            }
        }
        t.popup = @import("viewmenu.zig").Menu.open(t.image, p, button, 0, 0, t.labels.items, t.font);
    }
    fn choose(t: *Terminal, button: u32, index: usize) !void {
        const menu = t.menu;
        if (button == 2) {
            const e = menu.current orelse return;
            t.command_focus = false;
            if (index == 3) {
                const needle = e.text[e.dot.start..e.dot.end];
                if (needle.len == 0) return;
                const at = if (std.mem.find(u8, e.text[e.dot.end..], needle)) |pos| e.dot.end + pos else std.mem.find(u8, e.text, needle) orelse return;
                e.dot = span(at, at + needle.len);
                try t.reveal(e);
            } else _ = try t.key(switch (index) {
                0 => 24,
                1 => 22,
                2 => 3,
                4 => 26,
                5 => 25,
                else => return,
            });
            return;
        }
        const old = menu.current;
        switch (index) {
            0 => {
                menu.current = try menu.create("");
                menu.current.?.loaded = true;
            },
            1 => {
                const e = old orelse return;
                if (e.dirty() and t.close_warning != e) {
                    t.close_warning = e;
                    try t.log.writer.writeAll("?changed file, repeat close to discard\n");
                    return;
                }
                for (menu.files.items, 0..) |file, i| if (file == e) {
                    _ = menu.files.orderedRemove(i);
                    menu.current = if (menu.files.items.len == 0) null else menu.files.items[@min(i, menu.files.items.len - 1)];
                    break;
                };
            },
            2 => {
                t.command_focus = false;
                _ = try t.key(19);
                return;
            },
            else => menu.current = menu.files.items[index - files.len],
        }
        t.close_warning = null;
        t.typing = null;
        t.origin = 0;
        t.command_focus = menu.current == null;
        if (menu.current) |e| {
            menu.load(e);
            try t.reveal(e);
        }
    }
    fn mouse(t: *Terminal, event: X.Mouse) !void {
        var m = event;
        if (m.buttons & 1 != 0 and m.primary != 1) m.buttons = (m.buttons & ~@as(u32, 1)) | m.primary;
        const pressed = m.buttons & ~t.buttons;
        t.buttons = m.buttons;
        const point = draw.Pt(m.x, m.y);
        if (t.popup) |*popup| {
            if (m.buttons & popup.button != 0) {
                if (point.y < popup.rect.min.y) popup.start -|= 1;
                if (point.y >= popup.rect.max.y and popup.start + popup.count < t.labels.items.len) popup.start += 1;
            }
            popup.hit(point);
            if (m.buttons != popup.button) {
                const button = popup.button;
                const selected = popup.selected;
                t.popup = null;
                if (m.buttons == 0) if (selected) |index| try t.choose(button, index);
            }
            return;
        }
        if (m.buttons == 0) t.chord = false;
        if (m.buttons & 1 == 0) t.anchor = null;
        if (m.buttons & 1 != 0 and t.anchor != null and pressed & 6 != 0) {
            t.chord = true;
            _ = try t.key(if (pressed & 2 != 0) 24 else 22);
            return;
        }
        if (t.chord) return;
        if (pressed == 4 or (pressed == 2 and m.y >= top)) {
            t.typing = null;
            return t.openMenu(point, pressed);
        }
        if (pressed != 0) t.typing = null;
        if (m.y < top) {
            if (pressed & 1 != 0) {
                t.command_focus = true;
                var f = try t.commandView();
                defer f.deinit();
                const pos = f.charOfPoint(point);
                if (pos >= f.p0) t.caret += offset(t.line.items[t.caret..], pos - f.p0) else {
                    for (0..f.p0 - pos) |_| t.caret = back(t.line.items, t.caret);
                }
            }
            return;
        }
        const e = t.menu.current orelse return;
        if (pressed & 24 != 0) {
            for (0..3) |_| {
                if (pressed & 8 != 0) {
                    t.origin = t.origin -| 1;
                    while (t.origin != 0 and e.text[t.origin - 1] != '\n') t.origin -= 1;
                } else t.origin = endLine(e.text, t.origin);
            }
        }
        if (m.buttons & 1 != 0) {
            t.command_focus = false;
            var f = try t.body(e);
            defer f.deinit();
            const p = t.origin + offset(e.text[t.origin..], f.charOfPoint(draw.Pt(m.x, m.y)));
            const anchor = @min(e.text.len, t.anchor orelse p);
            t.anchor = anchor;
            e.dot = span(@min(p, anchor), @max(p, anchor));
        }
    }
};
pub fn graphicalEnabled(env: *const std.process.Environ.Map) bool {
    const display: Str = env.get("PLAN9_DISPLAY") orelse "";
    return (@import("builtin").os.tag == .windows and display.len == 0) or @import("window.zig").enabled(env);
}
pub fn graphical(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, args: Args) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = env.get("PLAN9") orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    var font = try Terminal.Font.open(io, gpa, try std.fs.path.join(a, &.{ base, "font/fixed/unicode.9x15.font" }));
    defer font.deinit();
    var x: Terminal.X = undefined;
    try x.openResizable(io, gpa, env, "sam", 800, 600);
    defer x.close();
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .shell = .{ .env = env, .graphical = true }, .a = a, .io = io, .scratch = gpa, .out = &log.writer };
    menu.shell.dir = try std.process.currentPathAlloc(io, a);
    for (args) |path| {
        if (std.mem.startsWith(u8, path, "-")) return error.Usage;
        _ = try menu.add(path);
    }
    if (args.len == 0) _ = try menu.add("");
    menu.current = menu.files.items[0];
    menu.load(menu.current.?);
    var t = Terminal{ .menu = &menu, .font = &font, .log = &log, .image = try Terminal.Image.init(gpa, Terminal.draw.Rect(0, 0, 800, 600), Terminal.draw.XRGB32) };
    defer t.image.deinit();
    t.clip.attach(io, env, &x);
    defer t.clip.deinit(gpa);
    defer t.labels.deinit(gpa);
    const open = @import("samopen.zig");
    var storage: [8]open.Request = undefined;
    var inbox = open.Inbox{ .a = gpa, .io = io, .queue = .init(&storage) };
    inbox.start(env);
    defer inbox.deinit();
    var repaint = true;
    while (true) {
        if (inbox.service != null) {
            var req: [1]open.Request = undefined;
            if (try inbox.queue.get(io, &req, 0) != 0) {
                try t.openLocation(req[0].file());
                try x.foreground();
                repaint = true;
            }
        }
        if (repaint) {
            try t.paint();
            try x.present(t.image);
            repaint = false;
        }
        if (inbox.service != null and !try x.waitEvent(40)) continue;
        repaint = true;
        switch (try x.event()) {
            .key => |k| if (!try t.key(k)) break,
            .mouse => |m| try t.mouse(m),
            .close => {
                if (@import("builtin").os.tag != .windows or !t.menu.dirty() or t.warned) break;
                x.closing = false;
                t.warned = true;
                t.menu.quit_warned = true;
                try t.log.writer.writeAll("?changed files, close again to discard\n");
            },
            .ignored => if (x.takeResize()) |size| try t.resize(size.w, size.h),
            else => {},
        }
    }
    return 0;
}

test "sam accepts blanks between relative address signs and their operands" {
    const t = std.testing;
    const text = "aa\nb\nαbcλ\n";
    try t.expectEqual(span(3, 5), try resolveAddress(t.allocator, text, span(0, 0), "1 + 1"));
    try t.expectEqual(span(2, 2), try resolveAddress(t.allocator, text, span(0, 0), "2 -\t#1"));
    try t.expectEqual(span(5, 7), try resolveAddress(t.allocator, text, span(0, 0), "1 + /α/"));
}

test "sam reverse context searches preserve overlaps and line anchors" {
    const t = std.testing;
    const text = "ababa\nλababa";
    try t.expectEqual(span(10, 13), try resolveAddress(t.allocator, text, span(0, 0), "?aba?"));
    try t.expectEqual(span(2, 5), try resolveAddress(t.allocator, text, span(6, 6), ".-/aba/"));
    try t.expectEqual(span(0, 5), try resolveAddress(t.allocator, text, span(6, 6), "?a.*a?"));
    try t.expectEqual(span(2, 5), try resolveAddress(t.allocator, text, span(0, 0), "#6?aba?"));
    try t.expectEqual(span(8, 11), try resolveAddress(t.allocator, text, span(0, 0), "#6-?aba?"));
    try t.expectEqual(span(8, 11), try resolveAddress(t.allocator, text, span(6, 6), ".+/aba/"));
    try t.expectError(error.Search, resolveAddressWithin(t.allocator, text, span(0, 0), "/aba$/", span(0, 3)));
}

test "in-memory edits have no process runner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Str{ "!echo test", ",|cat", ",>cat", ",<echo test" }) |script| {
        try std.testing.expectError(error.Command, editBuffer(arena.allocator(), std.testing.allocator, "abc", span(0, 3), script));
    }
}

test "sam resize clips tiny panes and reveals a Unicode caret after long-line wrapping" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env }, .out = &log.writer };
    const e = try menu.add("");
    menu.current = e;
    const text = try a.alloc(u8, 10000);
    for (0..5000) |i| @memcpy(text[2 * i ..][0..2], "λ");
    e.text = text;
    e.dot = span(8000, 8000);
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 800, 600), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    try term.resize(3, 3);
    try term.paint();
    term.origin = 0;
    try term.resize(160, 195);
    try term.paint();
    var f = try term.body(e);
    defer f.deinit();
    try t.expect(term.origin != 0 and term.origin % 2 == 0);
    try t.expect(f.p0 < f.count());
    try t.expectEqual(e.dot.start, term.origin + offset(e.text[term.origin..], f.p0));
}

test "sam blank file lists create and select nameless files without closing them" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var m = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const original = try m.add("main");
    original.loaded = true;
    m.current = original;
    try t.expectError(error.Blank, m.command("B"));
    try t.expectError(error.Blank, m.command("b\tmain"));
    try t.expectError(error.Blank, m.command("D\tmain"));
    try t.expectError(error.Newline, m.command("D "));
    try t.expectEqual(original, m.current.?);
    try m.command("B ");
    const first = m.current.?;
    try m.command("a/α/");
    try m.command("B\t");
    const second = m.current.?;
    try t.expect(first != second);
    try m.command("b ");
    try t.expectEqual(first, m.current.?);
    try t.expectError(error.Newline, m.command("D  "));
    try t.expect(!first.close_warned);
    try m.command("D");
    try t.expect(first.close_warned);
    try m.command("a/β/");
    try m.command("D");
    try t.expectEqualStrings("αβ", m.current.?.text);
    try m.command("D");
    try t.expectEqual(null, m.current);
    try m.command("b ");
    try t.expectEqual(second, m.current.?);
    try t.expectEqual(2, std.mem.count(u8, log.written(), "?changes to \"nameless file\"\n"));
}

test "sam quit warning survives inspection and resets after new changes or redo" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    menu.current = try menu.add("");
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 320, 225), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    defer term.line.deinit(t.allocator);
    for ([_]Str{ "a/x/", " q ", "a/y/", "q", "u", "u-", "q", ",p" }) |cmd| {
        try term.line.appendSlice(t.allocator, cmd);
        try t.expect(try term.execute());
    }
    try t.expectEqual(3, std.mem.count(u8, log.written(), "?changed files\n"));
    try t.expect(std.mem.endsWith(u8, log.written(), ",p\nxy"));
    try term.line.appendSlice(t.allocator, "\tq\t");
    try t.expect(!try term.execute());
}

test "sam keyboard editing and headless clipboard preserve Unicode and CRLF" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env }, .out = &log.writer };
    const e = try menu.add("");
    menu.current = e;
    e.text = "αb\r\nλc";
    e.clean();
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 320, 225), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    defer term.clip.deinit(t.allocator);
    const kb = @import("keyboard.zig");
    for ([_]u32{ 27, kb.Kright, kb.Kdown, kb.Kdel, 10, '🚀' }) |k| _ = try term.key(k);
    try t.expectEqualStrings("αb\r\nλ\r\n🚀", e.text);
    _ = try term.key(26);
    try t.expect(!e.dirty());
    for ([_]u32{ 1, 24, 22 }) |k| _ = try term.key(k);
    try t.expectEqualStrings("αb\r\nλc", e.text);
    try t.expect(e.dirty());
    for ([_]u32{ kb.Khome, kb.Kright, kb.Kright, kb.Kdel }) |k| _ = try term.key(k);
    try t.expectEqualStrings("αbλc", e.text);
}

test "sam mouse menus edit, cancel, switch and protect dirty files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env }, .out = &log.writer };
    const e = try menu.add("α");
    menu.current = e;
    e.loaded = true;
    e.text = "αβ αβ";
    e.clean();
    e.dot = span(0, 4);
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 320, 320), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    defer term.clip.deinit(t.allocator);
    defer term.labels.deinit(t.allocator);
    const pick = struct {
        fn run(s: *Terminal, button: u32, row: ?usize) !void {
            try s.mouse(.{ .buttons = button, .x = 150, .y = 160, .time = 0 });
            try s.paint();
            const m = s.popup.?;
            const y = if (row) |i| m.rect.min.y + m.row * @as(i32, @intCast(i)) + 2 else 0;
            try s.mouse(.{ .buttons = button, .x = 150, .y = y, .time = 1 });
            try s.mouse(.{ .buttons = 0, .x = 150, .y = y, .time = 2 });
        }
    }.run;
    try pick(&term, 2, null);
    try t.expectEqualStrings("αβ αβ", e.text);
    try pick(&term, 2, 3);
    try t.expectEqual(span(5, 9), e.dot);
    try pick(&term, 2, 0);
    try t.expectEqualStrings("αβ ", e.text);
    try pick(&term, 2, 1);
    try t.expectEqualStrings("αβ αβ", e.text);
    try pick(&term, 4, 0);
    const other = menu.current.?;
    try t.expect(other != e);
    _ = try term.key('δ');
    try pick(&term, 4, 4);
    try t.expectEqual(e, menu.current.?);
    try pick(&term, 4, 3);
    try pick(&term, 4, 1);
    try t.expectEqual(other, menu.current.?);
    try pick(&term, 4, 1);
    try t.expectEqual(e, menu.current.?);
}

test "sam undo and redo follow simultaneous edits without overwriting a newer branch" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env }, .out = &log.writer };
    const x = try menu.add("x");
    const y = try menu.add("y");
    menu.current = x;
    x.loaded = true;
    y.loaded = true;
    x.quiet = true;
    y.quiet = true;
    try menu.command("X ,a/α/");
    try menu.command("u");
    try t.expect(!x.dirty() and !y.dirty());
    try menu.command("u-");
    try t.expectEqualStrings("α", x.text);
    try t.expectEqualStrings("α", y.text);
    menu.current = y;
    try menu.command(",c/β/");
    menu.current = x;
    try menu.command("u");
    try t.expect(!x.dirty());
    try t.expectEqualStrings("β", y.text);
    try menu.command("f foo");
    try menu.command("u-1");
    try t.expectEqualStrings("foo", x.name);
    try menu.command("u");
    try t.expectEqualStrings("x", x.name);
    try t.expect(!x.dirty());
}

test "sam grouped filename edits restore menu order and duplicates on undo and redo" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const first = try menu.add("a");
    const second = try menu.add("b");
    first.loaded = true;
    second.loaded = true;
    menu.current = first;
    try t.expectEqual(.done, try continuation(a, "X f a"));
    try t.expectEqual(.done, try continuation(a, "X/a/ f i"));
    try menu.command("X/a/ f z");
    try t.expectEqual(second, menu.files.items[0]);
    try t.expectEqual(first, menu.current.?);
    try menu.command("u");
    try t.expectEqual(first, menu.files.items[0]);
    try menu.command("X f b");
    try t.expectEqual(first, menu.find("b").?);
    try menu.command("u");
    try t.expectEqual(first, menu.find("a").?);
    try t.expectEqual(second, menu.find("b").?);
    try menu.command("u-");
    try t.expectEqual(first, menu.find("b").?);
    try t.expectEqual(4, std.mem.count(u8, log.written(), "duplicate file name"));
    try menu.command("X f ");
    try t.expectEqualStrings("", first.name);
    try t.expectEqualStrings("", second.name);
}

test "sam first write logs a reversible name only after a successful save" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const e = try menu.add("");
    menu.current = e;
    menu.load(e);
    try menu.changeDir(try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path }));
    try menu.command("a/αβ/");
    try menu.command("w missing/file");
    try t.expect(std.mem.indexOf(u8, log.written(), "?can't create ") != null);
    try t.expectEqualStrings("", e.name);
    try t.expectEqual(1, e.history.items.len);
    try menu.command("w first");
    try t.expect(!e.dirty());
    try t.expectEqualStrings("first", e.name);
    try menu.command("u");
    try t.expectEqualStrings("", e.name);
    try t.expectEqualStrings("αβ", e.text);
    try t.expect(e.dirty());
    try menu.command("u-");
    try t.expectEqualStrings("first", e.name);
    try t.expect(!e.dirty());
    try menu.command("#1w copy");
    try t.expectEqual(1, std.mem.count(u8, log.written(), "(new file)"));
    try t.expectEqual(2, std.mem.count(u8, log.written(), "last char not newline"));
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("αβ", try tmp.dir.readFile(t.io, "first", &buf));
    try t.expectEqualStrings("", try tmp.dir.readFile(t.io, "copy", &buf));
}

test "sam save warns for every external revision until a repeated write confirms it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "original\n" });
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const e = try menu.add(path);
    menu.current = e;
    menu.load(e);
    try menu.command(",c/edit/");
    for ([_]Str{ "changed\n", "newer\n" }) |revision| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = revision });
        try menu.command("w");
        try t.expect(e.dirty());
        var buf: [32]u8 = undefined;
        try t.expectEqualStrings(revision, try tmp.dir.readFile(t.io, "file", &buf));
    }
    try t.expectEqual(2, std.mem.count(u8, log.written(), "write might change good version"));
    try menu.command("w");
    try t.expect(!e.dirty());
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("edit", try tmp.dir.readFile(t.io, "file", &buf));
}

test "sam cd rebinds loaded and lazy names, write targets and undo without moving process cwd" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    const base = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path });
    try tmp.dir.createDir(t.io, "a", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "original\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/other", .data = "next\n" });
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", base);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .dir = base, .graphical = true }, .out = &log.writer };
    const e = try menu.add("file");
    const other = try menu.add("a/other");
    menu.current = e;
    menu.load(e);
    try menu.command("f renamed");
    try menu.command("cd a");
    try menu.command("u");
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ base, "file" }), e.name);
    try t.expect(!e.dirty());
    try menu.command("b other");
    try t.expectEqual(other, menu.current.?);
    try t.expectEqualStrings("next\n", other.text);
    try menu.command(",c/saved/");
    try menu.command("w");
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("saved", try tmp.dir.readFile(t.io, "a/other", &buf));
    try menu.command("cd");
    try t.expectEqualStrings("file", e.name);
    try t.expectEqualStrings(cwd, try std.process.currentPathAlloc(t.io, a));
}

test "sam quoted transfers preserve Unicode and grouped undo across both files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const first = try menu.add("source");
    const second = try menu.add("dest");
    first.loaded = true;
    second.loaded = true;
    first.text = "αβ\nγ\n";
    second.text = "λ🚀\n";
    menu.current = first;
    try menu.command("1m\"dest\"$");
    try t.expectEqualStrings("γ\n", first.text);
    try t.expectEqualStrings("λ🚀\nαβ\n", second.text);
    try t.expectEqual(first, menu.current.?);
    try t.expectEqual(span(7, 7), second.dot);
    try menu.command("u");
    try t.expectEqualStrings("αβ\nγ\n", first.text);
    try t.expectEqualStrings("λ🚀\n", second.text);
    try menu.command("2p");
    try menu.command("1t\"dest\"0");
    try t.expectEqualStrings("αβ\nλ🚀\n", second.text);
    try t.expectEqual(span(0, 4), second.dot);
    try t.expectEqualStrings("αβ\nγ\n", first.text);
    try t.expectError(error.Overlap, menu.command("1m#1"));
    try t.expectError(error.FileSearch, menu.command("1t\"no-file\"$"));
}

test "sam single file commands distinguish omitted names, blanks and extra words" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = Io.Writer.Allocating.init(arena.allocator());
    var e = Editor{ .io = t.io, .text = "α\n", .dot = span(0, 0), .name = "original", .a = arena.allocator(), .scratch = t.allocator, .out = &out.writer };
    try e.command("f");
    try t.expectEqualStrings("original", e.name);
    for ([_]Str{ "e ", "w\t", "r  " }) |cmd| try t.expectError(error.NoName, e.command(cmd));
    for ([_]Str{ "f a b", "r a b", "e a\tb", "w a b" }) |cmd| try t.expectError(error.Newline, e.command(cmd));
    try t.expectEqual(0, e.history.items.len);
    try e.command("f  \t");
    try t.expectEqualStrings("", e.name);
    try t.expect(e.dirty());
    try e.command("u");
    try t.expectEqualStrings("original", e.name);
    try e.command("f \tnew\t  ");
    try t.expectEqualStrings("new", e.name);
    try t.expectEqualStrings("α\n", e.text);
}

test "sam rejects trailing text before changing the addressed range" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = Io.Writer.Allocating.init(arena.allocator());
    var e = Editor{ .text = "first\nsecond\n", .dot = span(6, 13), .a = arena.allocator(), .scratch = t.allocator, .out = &out.writer };
    for ([_]Str{ "1d extra", "1pfoo", "1c/edit/other", "1s/i/x/other", "1kfoo", "1t$x" }) |invalid| {
        try t.expectError(error.Newline, e.command(invalid));
        try t.expectEqualStrings("first\nsecond\n", e.text);
        try t.expectEqual(span(6, 13), e.dot);
    }
    // Standalone sam has no Acme =+ mode. Enable position output
    // as in Menu.create so the quiet editor does not bypass the command.
    e.quiet = false;
    try t.expectError(error.Newline, e.command("1=+"));
    try t.expectEqual(0, e.history.items.len);
    try t.expectEqualStrings("", out.written());
}

test "graphical sam collects nested groups and multiline literal text until the closing line" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const e = try menu.add("");
    menu.current = e;
    e.loaded = true;
    e.text = "abc";
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 320, 225), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    for (",{\n{\nc\nq\n}\n!echo literal\n/\\\n.\n}\n") |c| try t.expect(try term.key(c));
    try t.expectEqualStrings("abc", e.text);
    for ("}\n") |c| try t.expect(try term.key(c));
    try t.expectEqualStrings("q\n}\n!echo literal\n/\\\n", e.text);
    for ("u\n,c\ncancel\n\x07") |c| try t.expect(try term.key(c));
    try t.expectEqualStrings("abc", e.text);
    try t.expect(!term.input_text and term.groups == 0 and term.pending.items.len == 0);
}

test "sam command caret stays visible in wrapped output and moves over entire Unicode characters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var font = try Terminal.Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    var term = Terminal{ .font = &font, .menu = &menu, .log = &log, .image = try Terminal.Image.init(t.allocator, Terminal.draw.Rect(0, 0, 68, 225), Terminal.draw.XRGB32) };
    defer term.image.deinit();
    for (0..300) |_| try log.writer.writeAll("long output\t");
    for (0..100) |_| _ = try term.key('λ');
    const kb = @import("keyboard.zig");
    for ([_]u32{ kb.Kleft, 'β', kb.Kleft, kb.Kbs, 'X' }) |k| _ = try term.key(k);
    try t.expectEqualStrings("Xβλ", term.line.items[196..]);
    var f = try term.commandView();
    defer f.deinit();
    try t.expect(Terminal.draw.ptinrect(f.pointOfChar(f.p0), f.r));
    _ = try term.key(kb.Khome);
    try term.paint();
    try t.expectEqual(0, term.caret);
    _ = try term.key(kb.Kend);
    try t.expectEqual(term.line.items.len, term.caret);
}

test "sam nested transfers stage multiple targets and discard the whole group on failure" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const source = try menu.add("src");
    const left = try menu.add("left");
    const right = try menu.add("right");
    for (menu.files.items) |file| file.loaded = true;
    source.text = "α\nβ\nγ\n";
    left.text = "a\n";
    right.text = "b\n";
    menu.current = source;
    for ([_]Str{ "z", "1sast", "2s/absent/replacement/" }, 0..) |invalid, i| {
        const script = try std.mem.concat(a, u8, &.{ "{\n1m\"left\"0\n", invalid, "\n}\n" });
        var in = Io.Reader.fixed(script);
        try t.expectError(if (i == 2) error.Substitution else error.Reported, menu.command((try readCommand(a, &in, 0)).?));
        try t.expectEqualStrings("α\nβ\nγ\n", source.text);
        try t.expectEqualStrings("a\n", left.text);
        for (menu.files.items) |file| try t.expectEqual(0, file.history.items.len);
    }
    var failed = Io.Reader.fixed("{\n1m\"left\"0\n2t\"right\"$\n3t\"left\"0x\n}\n");
    try t.expectError(error.Newline, menu.command((try readCommand(a, &failed, 0)).?));
    try t.expectEqualStrings("α\nβ\nγ\n", source.text);
    try t.expectEqualStrings("a\n", left.text);
    try t.expectEqualStrings("b\n", right.text);
    for (menu.files.items) |file| try t.expectEqual(0, file.history.items.len);
    var group = Io.Reader.fixed(",x {\nt\"left\"0\nm\"right\"$\n}\n");
    try menu.command((try readCommand(a, &group, 0)).?);
    try t.expectEqualStrings("", source.text);
    try t.expectEqualStrings("α\nβ\nγ\na\n", left.text);
    try t.expectEqualStrings("b\nα\nβ\nγ\n", right.text);
    for (menu.files.items) |file| try t.expectEqual(1, file.history.items.len);
    try menu.command("u");
    try t.expectEqualStrings("α\nβ\nγ\n", source.text);
    try t.expectEqualStrings("a\n", left.text);
    try t.expectEqualStrings("b\n", right.text);
    try menu.command("u-1");
    try t.expectEqualStrings("b\nα\nβ\nγ\n", right.text);
}

test "sam Y loops use one destination snapshot across all source files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const first = try menu.add("first");
    const second = try menu.add("second");
    const dst = try menu.add("dest");
    for (menu.files.items) |file| file.loaded = true;
    first.text = "α\nβ\n";
    second.text = "γ\nδ\n";
    dst.text = "tail";
    menu.current = dst;
    try menu.command("Y/dest/ ,x m\"dest\"0");
    try t.expectEqualStrings("", first.text);
    try t.expectEqualStrings("", second.text);
    try t.expectEqualStrings("α\nβ\nγ\nδ\ntail", dst.text);
    try t.expectEqual(1, dst.history.items.len);
    try menu.command("u");
    try t.expectEqualStrings("α\nβ\n", first.text);
    try t.expectEqualStrings("γ\nδ\n", second.text);
    try t.expectEqualStrings("tail", dst.text);
    try t.expectError(error.NestedFileLoop, menu.command("X Y/other/ ,p"));
    try menu.command(",g/tail/X/first|second/ ,c/changed/");
    try t.expectEqualStrings("changed", first.text);
    try t.expectEqualStrings("changed", second.text);
    try t.expectEqualStrings("tail", dst.text);
    try t.expectEqual(dst, menu.current.?);
    menu.current = first;
    try menu.command("u");
    try t.expectEqualStrings("α\nβ\n", first.text);
    try t.expectEqualStrings("γ\nδ\n", second.text);
}

test "sam quoted range operands retain the original file until a valid selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var log = Io.Writer.Allocating.init(a);
    var menu = Menu{ .a = a, .io = t.io, .scratch = t.allocator, .shell = .{ .env = &env, .graphical = true }, .out = &log.writer };
    const src = try menu.add("src");
    const dst = try menu.add("dst");
    menu.current = src;
    src.loaded = true;
    src.text = "line\n";
    try t.expectError(error.NoAddress, menu.command("\"dst\"1n"));
    try t.expect(!dst.loaded);
    try t.expectEqual(src, menu.current.?);
    dst.loaded = true;
    dst.text = "αβ\nγδ\n";
    try t.expectError(error.Order, menu.command("\"dst\"1,2p"));
    try t.expectError(error.Address, menu.command("\"dst\"8p"));
    try t.expectEqual(src, menu.current.?);
    try menu.command("\"dst\"1;#1p");
    try t.expectEqual(dst, menu.current.?);
    try t.expectEqualStrings("α", log.written());
    try menu.command("{7:\"src\"1p2:2p");
    try t.expectEqual(dst, menu.current.?);
    try t.expectEqualStrings("αline\nγδ\n", log.written());
}

test "sam substitutions keep document anchors and allow zero-width ranges at the search limit" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "αβ\nγδ";
    var out = Io.Writer.Allocating.init(a);
    var e = Editor{ .a = a, .scratch = t.allocator, .text = text, .out = &out.writer, .dot = span(0, 0) };
    try t.expectError(error.Substitution, e.command("#1,#2s/^/x/"));
    try t.expectError(error.Substitution, e.command("#1,#2s/$/x/"));
    try e.command("#1,#2s/(.+)$/[\\1]/");
    try t.expectEqualStrings("α[β]\nγδ", e.text);
    try e.command("u");
    try e.command(",s/.*$/x/g");
    try t.expectEqualStrings("x\nγδ", e.text);
    try e.command("u");
    try e.command(",s/x*/Q/g");
    try t.expectEqualStrings("QαQβQ\nQγQδQ", e.text);
    try e.command("u");
    try e.command("0s/^/zero/");
    try t.expectEqualStrings("zeroαβ\nγδ", e.text);
}

test "sam matching replacements change revision and undo restores menu markers independently" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var e = Editor{ .a = a, .scratch = t.allocator, .text = "aa\n", .out = &out.writer, .dot = span(0, 0) };
    try e.command("1s/a/a/");
    try t.expect(e.modified and e.dirty());
    e.clean();
    try e.command("u");
    try t.expect(!e.modified and e.dirty());
    try e.command("u-1");
    try t.expect(!e.modified and !e.dirty());
    try e.command("u");
    try e.command("1s/a/a/");
    try t.expect(e.modified and e.dirty());
}

test "sam marks follow edits before the range and preserve their rune width" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]struct { Str, Str }{
        .{ "0a/é/", "λβδ\n" },
        .{ "1d", "λβδ\n" },
        .{ "1c/曲/", "曲λβδ" },
        .{ "2i/曲/", "曲λβδ" },
        .{ "#3,#6d", "\nZ\n" },
        .{ "1t0", "λβδ\n" },
    }) |case| {
        var e = Editor{ .a = a, .out = &out.writer, .text = "abc\nλβδ\nZ\n", .dot = span(0, 0) };
        try e.command("2k");
        try e.command(case[0]);
        try e.command("'p");
        try t.expectEqualStrings(case[1], out.written());
        out.clearRetainingCapacity();
        try e.command("u");
        try e.command("'p");
        try t.expectEqualStrings("λβδ\n", out.written());
        out.clearRetainingCapacity();
    }
}

test "sam marks observe the 50 rune merge gap across a move" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]usize{ 50, 51 }) |gap| {
        var text = Io.Writer.Allocating.init(a);
        try text.writer.writeAll("x");
        for (0..gap) |_| try text.writer.writeAll("二");
        var e = Editor{ .a = a, .out = &out.writer, .text = text.written(), .dot = span(0, 0) };
        try e.command("#2,#3k");
        try e.command("0,#1m$");
        try t.expectEqual(if (gap == 50) span(6, 9) else span(3, 6), e.mark);
    }
}

test "sam redo replays the move over the intermediate undo mark before clipping" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]Str{ "abc\nxyz\n123\n", "a二é\nλβδ\n🎵Z涼\n" }) |text| {
        for ([_]Str{ "1m$", "3m0" }) |cmd| {
            var e = Editor{ .a = a, .out = &out.writer, .text = text, .dot = span(0, 0) };
            try e.command("2k");
            const original = e.mark;
            try e.command(cmd);
            const moved = e.text;
            try t.expectEqual(4, runeCount(moved[0..e.mark.start]));
            try t.expectEqual(8, runeCount(moved[0..e.mark.end]));
            for ([_]usize{ moved.len, 0 }) |at| {
                try e.command("u");
                try t.expectEqualStrings(text, e.text);
                try t.expectEqual(original, e.mark);
                try e.command("u-1");
                try t.expectEqualStrings(moved, e.text);
                try t.expectEqual(span(at, at), e.mark);
            }
        }
    }
}

test "sam moves shift dot across unmerged gaps and restore it on redo" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]usize{ 50, 51 }) |gap| {
        var text = Io.Writer.Allocating.init(a);
        try text.writer.writeAll("x");
        for (0..gap) |_| try text.writer.writeAll("二");
        var e = Editor{ .a = a, .out = &out.writer, .text = text.written(), .dot = span(0, 1) };
        try e.command("0,#1m$");
        const moved = if (gap == 50) span(0, 3) else span(153, 154);
        try t.expectEqual(moved, e.dot);
        try e.command("u");
        try t.expectEqual(span(0, 1), e.dot);
        try e.command("u-1");
        try t.expectEqual(moved, e.dot);
    }
}

test "sam redo replays a selection made after a move" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]Str{ "1m$", "3m0" }) |cmd| {
        var e = Editor{ .a = a, .out = &out.writer, .text = "a二é\nλβδ\n🎵Z涼\n", .dot = span(0, 0) };
        try e.command("1p");
        const first = e.dot;
        try e.command(cmd);
        try e.command("2p");
        try e.command("u");
        try t.expectEqual(first, e.dot);
        try e.command("u-1");
        try t.expectEqual(span(e.text.len, e.text.len), e.dot);
    }
}

test "sam undo restores the selection at the first logged change in nested commands" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    const original = "a二é\nλβδ\n123\n";
    for ([_]struct { Str, Str }{
        .{ ",x/./s/β/long/\n", "β" },
        .{ ",x g/2/1d\n", "123\n" },
        .{ ",y/\\n/d\n", "a二é" },
        .{ ",v/missing/d\n", original },
        .{ "1{\nd\n}\n", "a二é\n" },
        .{ ",x {\ng/2/d\n}\n", "123\n" },
    }) |case| {
        var e = Editor{ .a = a, .out = &out.writer, .text = original, .dot = span(0, 0) };
        var input = Io.Reader.fixed(case[0]);
        try e.command((try readCommand(a, &input, 0)).?);
        try e.command("u");
        try t.expectEqualStrings(original, e.text);
        try t.expectEqualStrings(case[1], e.text[e.dot.start..e.dot.end]);
    }
}

test "sam group applies merged changes to the last requested selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    for ([_]usize{ 4, 50, 51 }) |gap| {
        var text = Io.Writer.Allocating.init(a);
        try text.writer.writeAll("abc\n");
        for (1..gap) |_| try text.writer.writeAll("二");
        try text.writer.writeAll("\n123\n");
        var e = Editor{ .a = a, .out = &out.writer, .text = text.written(), .dot = span(0, 0) };
        var input = Io.Reader.fixed("{\n1d\n3i/é/\n}\n");
        try e.command((try readCommand(a, &input, 0)).?);
        const selection = if (gap <= 50) @as(Str, "二") else "é";
        try t.expectEqualStrings(selection, e.text[e.dot.start..e.dot.end]);
        try e.command("u");
        try t.expectEqualStrings(text.written(), e.text);
        try e.command("u-1");
        try t.expectEqualStrings(selection, e.text[e.dot.start..e.dot.end]);
    }
}

test "sam rollback restores dot at the first edit of an addressed group" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var e = Editor{ .a = a, .out = &out.writer, .text = "abc\nxyz\n123\n", .dot = span(4, 8) };
    var input = Io.Reader.fixed(",{\n1d\n3s/missing/z/\n}\n");
    try t.expectError(error.Substitution, e.command((try readCommand(a, &input, 0)).?));
    try t.expectEqualStrings("abc\nxyz\n123\n", e.text);
    try t.expectEqual(span(0, e.text.len), e.dot);
    try t.expectEqual(0, e.history.items.len);
}

test "sam undo saves the Unicode mark from the first edit before a later k" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    const original = "a二é\nλβδ\n🎵Z涼\n";
    var e = Editor{ .a = a, .out = &out.writer, .text = original, .dot = span(0, 0) };
    try e.command("2k");
    var input = Io.Reader.fixed(",{\n1k\n1c/字/\n3k\n}\n");
    try e.command((try readCommand(a, &input, 0)).?);
    try t.expectEqualStrings("🎵Z涼\n", e.text[e.mark.start..e.mark.end]);
    try e.command("u");
    try t.expectEqualStrings("a二é\n", e.text[e.mark.start..e.mark.end]);
    try e.command("u-1");
    try t.expectEqualStrings("🎵Z涼\n", e.text[e.mark.start..e.mark.end]);
}

test "sam grouped semicolon addresses capture dot after evaluating the left operand" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    const original = "a二é\nλβδ\n🎵Z涼\n";
    var e = Editor{ .a = a, .out = &out.writer, .text = original, .dot = span(0, 0) };
    try e.command("#1,#5k");
    const mark = e.mark;
    var input = Io.Reader.fixed(",{\n2;3d\n}\n");
    try e.command((try readCommand(a, &input, 0)).?);
    try e.command("u");
    try t.expectEqualStrings("λβδ\n", e.text[e.dot.start..e.dot.end]);
    try t.expectEqual(mark, e.mark);
    var failed = Io.Reader.fixed(",{\n1d\n3k\n3s/missing/z/\n}\n");
    try t.expectError(error.Substitution, e.command((try readCommand(a, &failed, 0)).?));
    try t.expectEqualStrings(original, e.text);
    try t.expectEqual(mark, e.mark);
}
