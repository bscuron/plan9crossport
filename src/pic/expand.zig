//! Expand delimited definitions, preserving quoted text and nested arguments.
const std = @import("std");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Lexer = @import("layout.zig").Lexer;
fn at(s: Str) u8 {
    return if (s.len == 0) 0 else s[0];
}
fn space(s: Str) Str {
    return std.mem.trimStart(u8, s, " \t\r");
}
pub fn body(l: *Lexer) !Str {
    const s = space(l.rest);
    if (s.len < 2) return error.MissingBody;
    const close = if (s[0] == '{') @as(u8, '}') else s[0];
    var level: usize = 0;
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == close) {
            if (level == 0) {
                l.rest = s[i + 1 ..];
                return s[1..i];
            }
            level -= 1;
        } else if (s[i] == s[0]) level += 1;
    }
    return error.UnterminatedDefinition;
}
const grap_max_args = 100;
const pic_max_args = 32;

fn arguments(l: *Lexer, args: []Str) !usize {
    // The lexer looks ahead one character, before skipping whitespace.
    if (at(l.rest) != '(') return 0;
    l.rest = l.rest[1..];
    var n: usize = 0;
    var level: usize = 0;
    const s = l.rest;
    var start: usize = 0;
    var quote = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '"') quote = !quote;
        if (quote) continue;
        if (level == 0 and (s[i] == ',' or s[i] == ')')) {
            if (n >= args.len) return error.TooManyArguments;
            args[n] = s[start..i];
            n += 1;
            if (s[i] == ')') {
                l.rest = s[i + 1 ..];
                return n;
            }
            start = i + 1;
        } else if (s[i] == '(') level += 1 else if (s[i] == ')') level -= 1;
    }
    return error.UnterminatedArguments;
}
fn quoted(l: *Lexer) !Str {
    const token = l.take();
    if (token.len < 2 or token[0] != '"' or token[token.len - 1] != '"') return error.BadFilename;
    return token[1 .. token.len - 1];
}

// Copy thru preserves quotes and escape sequences for the next expansion.
// An unquoted field consumes a single trailing comma.
fn thruFields(a: Alloc, data: Str, args: []Str) !usize {
    var rest = space(data);
    var n: usize = 0;
    while (rest.len != 0) {
        if (n >= args.len) return error.TooManyArguments;
        var end: usize = 1;
        if (rest[0] == '"') {
            while (end < rest.len and rest[end] != '"') : (end += 1) {
                if (rest[end] == '\\' and end + 1 < rest.len) end += 1;
            }
            if (end == rest.len) {
                args[n] = try std.mem.concat(a, u8, &.{ rest, "\"" });
                return n + 1;
            }
            end += 1;
            args[n] = rest[0..end];
        } else {
            while (end < rest.len and std.mem.findScalar(u8, " \t\r,", rest[end]) == null) end += 1;
            args[n] = rest[0..end];
            if (end < rest.len and rest[end] == ',') end += 1;
        }
        rest = space(rest[end..]);
        n += 1;
    }
    return n;
}
// Grap's debug scanner needs the input stack transitions that disappear
// during expansion. Offsets refer to the resulting parser buffer.
pub const Expansion = struct {
    offset: usize,
    kind: enum { definition, call, argument, end_string, end_macro, resume_char },
    text: Str = "",
    body: Str = "",
    args: []const Str = &.{},
    // An argument can be consumed as part of another invocation before
    // the scanner sees any bytes of that invocation's replacement.
    inputs: []const Expansion = &.{},
    following: Str = "",
    count: usize = 1,
    end: usize = 0,
};
pub const Events = std.ArrayList(Expansion);
// Transfer argument pushes and pops through unchanged stretches of
// input. Calls consume their own slice, then subsequent offsets shift
// by the difference between the invocation and replacement lengths.
const Pending = struct {
    rest: []Expansion,
    fn take(p: *Pending, until: usize) []Expansion {
        var n: usize = 0;
        while (n < p.rest.len and p.rest[n].offset < until) n += 1;
        const result = p.rest[0..n];
        p.rest = p.rest[n..];
        return result;
    }
    fn emit(p: *Pending, a: Alloc, out: *Events, until: usize, at_output: usize) !void {
        for (p.take(until)) |event| {
            var copy = event;
            copy.offset = at_output -| (until - event.offset);
            try out.append(a, copy);
        }
    }
};
fn substitute(a: Alloc, text: Str, args: []const Str, events: ?*Events) !Str {
    var sub: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '$' or i + 1 == text.len or !std.ascii.isDigit(text[i + 1])) {
            try sub.append(a, text[i]);
            continue;
        }
        const start = i + 1;
        while (i + 1 < text.len and std.ascii.isDigit(text[i + 1])) i += 1;
        const index = try std.fmt.parseInt(usize, text[start .. i + 1], 10);
        // Grap clears unused slots in each argument frame. Reading one
        // still pushes and pops an empty string in the scanner trace.
        if (index > 0 and index <= grap_max_args) {
            const arg = if (index <= args.len) args[index - 1] else "";
            const offset = sub.items.len;
            if (events) |e| {
                try e.append(a, .{ .offset = offset, .kind = .argument, .text = arg });
                try e.append(a, .{ .offset = offset + (arg.len -| 1), .kind = .end_string });
            }
            try sub.appendSlice(a, arg);
        }
    }
    return sub.items;
}
/// Honor an enclosing roff preprocessor's logical line and filename.
/// SVG and TeX consume source directives without emitting roff requests.
pub fn lineDirective(line: Str, n: *usize, file: *Str, out: ?*std.Io.Writer) !bool {
    if (!std.mem.startsWith(u8, line, ".lf")) return false;
    var fields = std.mem.tokenizeAny(u8, line[3..], " \t\r");
    const value = std.fmt.parseInt(u32, fields.next() orelse return false, 10) catch return false;
    n.* = value;
    const name = fields.next();
    if (name) |s| file.* = s;
    if (out) |w| {
        try w.print(".lf {d}", .{value});
        if (name) |s| try w.print(" {s}", .{s});
        try w.writeByte('\n');
    }
    return true;
}
const mapping = @import("trace.zig");
const MacroInput = struct {
    lexer: *Lexer,
    parent: ?*const MacroInput,
    can_pause: bool,

    fn remaining(frame: *const MacroInput) *Lexer {
        var current = frame;
        while (current.lexer.rest.len == 0) current = current.parent orelse break;
        return current.lexer;
    }
};

// Follow references in the current definitions. An outer loop must
// collect the raw call even if only a nested macro changes a definition.
fn mentions(defs: *const Definitions, text: Str, keywords: []const Str) bool {
    var queue: [40]Str = undefined;
    queue[0] = text;
    var count: usize = 1;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var scan = Lexer{ .rest = queue[i] };
        while (true) {
            const token = scan.take();
            if (token.len == 0) break;
            for (keywords) |keyword| {
                if (std.mem.eql(u8, token, keyword)) return true;
            }
            const sub = defs.map.get(token) orelse continue;
            for (queue[0..count]) |seen| {
                if (sub.ptr == seen.ptr and sub.len == seen.len) break;
            } else {
                if (count == queue.len) return true;
                queue[count] = sub;
                count += 1;
            }
        }
    }
    return false;
}

// Preserve the row mapping used for error recovery in ordinary inline
// "copy thru" data. A nested file, however, may itself contain controls.
fn picStream(defs: *const Definitions, text: Str) bool {
    if (mentions(defs, text, &.{ "if", "for" })) return true;
    var scan = Lexer{ .rest = text };
    while (true) {
        const word = scan.take();
        if (word.len == 0) return false;
        if ((std.mem.eql(u8, word, "copy") or std.mem.eql(u8, word, "include")) and at(scan.peek()) == '"') return true;
    }
}

// Look ahead without consuming the source. Leave malformed delimiters
// to the normal parser, which may still be waiting on a macro expansion.
fn deferredTail(defs: *const Definitions, input: Lexer, word: Str) ?Str {
    const conditional = std.mem.eql(u8, word, "then");
    if (!conditional and !std.mem.eql(u8, word, "do")) return null;
    var end = input;
    const first = body(&end) catch return null;
    const second = if (conditional and end.accept("else")) body(&end) catch return null else "";
    // Braced pic arms are pushed scanner inputs, even when they only
    // print or draw. Other uses of "then" include line directions.
    if (defs.pic_controls and at(space(input.rest)) == '{') return end.rest;
    const actions = &[_]Str{ "define", "undef", "copy", "include" };
    return if (mentions(defs, first, actions) or mentions(defs, second, actions)) end.rest else null;
}

const ThruRow = struct {
    text: Str,
    line: usize,
    offset: usize,
    args: []const Str = &.{},
    events: []Expansion = &.{},
};

const Frame = struct { rest: Str, events: []Expansion };
const Pause = struct {
    offset: usize,
    tail: Str,
    lookahead_lines: usize = 0,
    stream: ?struct {
        origin: mapping.Origin,
        return_line: ?usize,
        rows: []const ThruRow = &.{},
        row_source: mapping.Origin,
        header: Str,
        template: ?Str,
        stop: []const Str,
    } = null,
    // Finish post-conditional text from the innermost macro first.
    calls: std.ArrayList(Frame) = .empty,
    pending: []Expansion = &.{},

    // A replacement ending in a macro name can consume arguments from
    // its caller. Rejoin the suspended frames through the caller's next
    // statement boundary, preserving the order of scanner transitions.
    pub fn resumeCalls(p: *Pause, a: Alloc) !Frame {
        var joined: std.ArrayList(u8) = .empty;
        var events: Events = .empty;
        for (p.calls.items) |call| {
            for (call.events) |event| {
                var shifted = event;
                shifted.offset += joined.items.len;
                try events.append(a, shifted);
            }
            try joined.appendSlice(a, call.rest);
        }
        if (joined.items.len != 0) {
            var next = Lexer{ .rest = p.tail };
            while (next.rest.len != 0) {
                const word = next.take();
                if (word.len == 0 or std.mem.eql(u8, word, ";")) break;
            }
            const consumed = p.tail[0 .. p.tail.len - next.rest.len];
            var pending = Pending{ .rest = p.pending };
            try pending.emit(a, &events, consumed.len, joined.items.len + consumed.len);
            p.pending = pending.rest;
            for (p.pending) |*event| event.offset -= consumed.len;
            try joined.appendSlice(a, consumed);
            p.tail = next.rest;
            p.lookahead_lines += std.mem.countScalar(u8, consumed, '\n');
        }
        return .{ .rest = joined.items, .events = events.items };
    }
};

pub const Definitions = struct {
    trace: ?*mapping.Trace = null,
    events: ?*Events = null,
    input_events: []Expansion = &.{},
    failed_copy: ?struct { header: Str, template: ?Str } = null,
    grap: bool = false,
    pic_controls: bool = false,
    // Stop at a control body that can change the input stream. Grap resumes
    // expansion after it has run the selected arm or all loop iterations.
    pause: ?Pause = null,
    map: std.StringHashMapUnmanaged(Str) = .empty,
    source: ?struct { out: *std.Io.Writer, file: Str, line: usize, resume_at: ?usize = null } = null,
    pub fn expand(self: *Definitions, io: std.Io, a: Alloc, input: Str, depth: usize) anyerror!Str {
        self.pause = null;
        self.failed_copy = null;
        const origin: ?mapping.Origin = if (self.source) |src| .{ .file = src.file, .first = src.line, .input = input, .resume_at = src.resume_at } else null;
        if (self.trace) |trace| {
            if (origin) |loc| if (loc.resume_at != null) try trace.record(a, 0, loc, 0, null);
        }
        const events = self.input_events;
        self.input_events = &.{};
        return self.expandAt(io, a, input, depth, 0, origin, events, null);
    }
    // If eprint swallowed the until marker, the scanner stays in thru
    // mode until the marker appears again or the copied file ends.
    pub fn swallowedStop(self: *Definitions, io: std.Io, a: Alloc, thru: *const mapping.Thru, skipped: Str, rest: *Str) !?Str {
        const stop = thru.until orelse return null;
        var args: [pic_max_args]Str = undefined;
        if (try thruFields(a, std.mem.trimEnd(u8, skipped, "\n"), &args) == 0 or !std.mem.eql(u8, args[0], stop)) return null;
        var rows: std.ArrayList(u8) = .empty;
        while (rest.len != 0) {
            const line = std.mem.sliceTo(rest.*, '\n');
            rest.* = rest.*[@min(line.len + 1, rest.len)..];
            const n = try thruFields(a, line, &args);
            if (n == 0) continue;
            if (std.mem.eql(u8, args[0], stop)) break;
            try rows.appendSlice(a, try substitute(a, thru.text, args[0..n], null));
            if (rows.items.len > 64 * 1024 * 1024) return error.ExpansionLimit;
        }
        const saved = self.trace;
        defer self.trace = saved;
        self.trace = null;
        return try self.expand(io, a, rows.items, 0);
    }
    fn expandAt(self: *Definitions, io: std.Io, a: Alloc, input: Str, depth: usize, base: usize, origin: ?mapping.Origin, inputs: []Expansion, caller: ?*const MacroInput) anyerror!Str {
        var pending = Pending{ .rest = inputs };
        if (depth >= 40) return error.RecursionLimit;
        var l = Lexer{ .rest = input };
        const frame = MacroInput{ .lexer = &l, .parent = caller, .can_pause = if (caller) |parent| parent.can_pause else (self.grap or self.pic_controls) and depth == 0 };
        const history = if (self.trace) |trace| trace.history else null;
        var recorded: usize = 0;
        var result: std.ArrayList(u8) = .empty;
        while (l.rest.len > 0) {
            if (self.trace) |trace| if (trace.failure != null) break;
            const before = l.rest;
            // A raw roff line (or grap's pic escape) belongs to the
            // downstream processor. Macro names and copy are literal here.
            const bol = input.len == before.len or input[input.len - before.len - 1] == '\n';
            if (bol and ((at(before) == '.' and (before.len == 1 or !std.ascii.isDigit(before[1]))) or (self.grap and (std.mem.startsWith(u8, before, "pic ") or std.mem.startsWith(u8, before, "pic\t"))))) {
                const end = std.mem.findScalar(u8, before, '\n') orelse before.len;
                try result.appendSlice(a, before[0..end]);
                l.rest = before[end..];
                continue;
            }
            const word = l.take();
            if (word.len == 0) {
                if (self.grap and depth > 0) try result.appendSlice(a, before);
                break;
            }
            if (word[0] == ';') {
                try result.appendSlice(a, before[0 .. before.len - l.rest.len]);
                continue;
            }
            const ws = before.len - l.rest.len - word.len;
            try result.appendSlice(a, before[0..ws]);
            if (self.grap and std.mem.eql(u8, word, "graph") and (at(l.rest) == ' ' or at(l.rest) == '\t')) {
                // Pass the placement through to pic without expanding
                // grap macro names or interpreting copy commands.
                const raw = std.mem.sliceTo(l.rest, '\n');
                try result.appendSlice(a, word);
                try result.appendSlice(a, raw);
                l.rest = l.rest[raw.len..];
                continue;
            }
            if (frame.can_pause) {
                if (deferredTail(self, l, word)) |tail| {
                    try result.appendSlice(a, word);
                    self.pause = .{ .offset = base + result.items.len, .tail = tail };
                    try result.appendSlice(a, l.rest[0 .. l.rest.len - tail.len]);
                    l.rest = tail;
                    break;
                }
            }
            if (std.mem.eql(u8, word, "define")) {
                const name = l.take();
                if (name.len == 0) return error.MissingName;
                const text = try body(&l);
                try self.map.put(a, name, text);
                if (self.events) |e| try e.append(a, .{ .offset = base + result.items.len, .kind = .definition, .text = before[ws .. before.len - l.rest.len] });
            } else if (std.mem.eql(u8, word, "undef")) {
                _ = self.map.remove(l.take());
            } else if (std.mem.eql(u8, word, "copy") or std.mem.eql(u8, word, "include")) {
                var file: ?Str = null;
                var template: ?Str = null;
                var until: ?Str = null;
                while (true) {
                    if (l.accept("thru") or l.accept("through")) {
                        var name: Str = "nameless";
                        if (self.map.get(l.peek())) |text| {
                            name = l.take();
                            template = text;
                        } else {
                            if (history) |h| {
                                // copythru pushes back the opening delimiter,
                                // so delimstr reads it a second time.
                                const marker = input.len - space(l.rest).len;
                                if (marker < input.len) {
                                    h.add(input[recorded .. marker + 1]);
                                    recorded = marker;
                                }
                            }
                            template = try body(&l);
                        }
                        // copythru stores the newline in the definition
                        // itself. Subsequent calls see it too.
                        const text = template.?;
                        if (!std.mem.endsWith(u8, text, "\n"))
                            template = try std.mem.concat(a, u8, &.{ text, "\n" });
                        try self.map.put(a, name, template.?);
                    } else if (l.accept("until")) {
                        until = try quoted(&l);
                    } else if (at(l.peek()) == '"') {
                        file = try quoted(&l);
                    } else break;
                }
                if (file == null and template == null) return error.MissingCopySource;
                const copy_end = input.len - l.rest.len;
                _ = l.accept(";");
                const resume_at = input.len - l.rest.len;
                const header = before[ws .. before.len - l.rest.len];
                if (history) |h| {
                    h.add(input[recorded..resume_at]);
                    recorded = resume_at;
                }
                const start = base + result.items.len;
                var data = if (file) |path| std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory) return err;
                    const trace = self.trace orelse return err;
                    try trace.record(a, start, origin orelse return err, if (self.grap) copy_end else resume_at, null);
                    trace.failure = .{ .path = path, .err = err };
                    if (self.events != null) self.failed_copy = .{ .header = header, .template = template };
                    break;
                } else l.rest;
                const parent = self.source;
                defer self.source = parent;
                var child = origin;
                if (file) |path| {
                    if (parent) |loc| {
                        child = .{ .file = path, .first = 1, .input = data, .resume_at = origin.?.resume_at orelse resume_at };
                        if (self.trace) |trace| try trace.record(a, start, child.?, 0, 1) else try loc.out.print(".lf 1 {s}\n", .{path});
                        self.source = .{ .out = loc.out, .file = path, .line = 1 };
                    }
                }
                const debug_stream = frame.can_pause and parent != null and self.events != null;
                const defer_stream = debug_stream or (frame.can_pause and parent != null and if (self.grap)
                    mentions(self, template orelse data, &.{ "then", "do", "copy", "include" })
                else
                    picStream(self, template orelse data));
                var stop_args: []const Str = &.{};
                var rows: std.ArrayList(ThruRow) = .empty;
                var row_line: usize = if (file != null) 1 else if (parent) |loc| loc.line + std.mem.countScalar(u8, input[0..resume_at], '\n') else 1;
                if (template) |text| {
                    const thru = if (!self.grap and self.trace != null and child != null and child.?.resume_at != null) blk: {
                        const saved = try a.create(mapping.Thru);
                        saved.* = .{ .text = text, .until = until, .history = if (history) |h| h.* else .{}, .first = child.?.input.len -| data.len };
                        break :blk saved;
                    } else null;
                    var total: usize = 0;
                    while (data.len != 0) : (row_line += 1) {
                        const end = std.mem.findScalar(u8, data, '\n') orelse data.len;
                        const line = data[0..end];
                        const after = data.len - end;
                        data = data[@min(end + 1, data.len)..];
                        var slots: [grap_max_args]Str = undefined;
                        const args = slots[0..if (self.grap) slots.len else pic_max_args];
                        const n = try thruFields(a, line, args);
                        if (n == 0) {
                            if (debug_stream) try rows.append(a, .{ .text = "", .line = row_line, .offset = 0 });
                            continue;
                        }
                        if (until) |stop| if (std.mem.eql(u8, args[0], stop)) {
                            if (debug_stream) stop_args = try a.dupe(Str, args[0..n]);
                            row_line += 1;
                            break;
                        };
                        var events: Events = .empty;
                        const sub = try substitute(a, text, args[0..n], if (debug_stream) &events else null);
                        if (defer_stream) {
                            // Substitute fields now, but evaluate each
                            // row's branches before expanding the following row.
                            total += sub.len + 1;
                            if (total > 64 * 1024 * 1024) return error.ExpansionLimit;
                            try rows.append(a, .{
                                .text = sub,
                                .line = row_line,
                                .offset = child.?.input.len -| after,
                                .args = if (debug_stream) try a.dupe(Str, args[0..n]) else &.{},
                                .events = events.items,
                            });
                            continue;
                        }
                        const row = if (self.trace) |trace| if (child) |loc| try trace.replace(a, base + result.items.len, loc, loc.input.len -| after) else null else null;
                        try result.appendSlice(a, try self.expandAt(io, a, sub, depth + 1, base + result.items.len, child, &.{}, null));
                        if (row) |event| {
                            // A thru row's final newline is the statement
                            // terminator, outside the diagnostic text.
                            self.trace.?.changes.items[event].thru = thru;
                            const terminator = self.grap and std.mem.endsWith(u8, result.items, "\n");
                            self.trace.?.changes.items[event].replacement_end = base + result.items.len - @as(usize, @intFromBool(terminator));
                        }
                        if (!std.mem.endsWith(u8, sub, "\n")) try result.append(a, '\n');
                        if (result.items.len > 64 * 1024 * 1024) return error.ExpansionLimit;
                    }
                }
                if (defer_stream) {
                    // After "until", resume scanning the rest of a copied
                    // file as statements. Inline data resumes the caller.
                    var stream = child.?;
                    stream.first = row_line;
                    stream.input = if (file != null) data else "";
                    if (file == null) l.rest = data;
                    self.pause = .{
                        .offset = start,
                        .tail = l.rest,
                        .stream = .{
                            .origin = stream,
                            .return_line = if (file == null) null else if (self.grap)
                                parent.?.line + std.mem.countScalar(u8, input[0 .. input.len - before.len], '\n')
                            else
                                parent.?.line + std.mem.countScalar(u8, input[0..resume_at], '\n') -| 1,
                            .rows = rows.items,
                            .row_source = child.?,
                            .header = header,
                            .template = template,
                            .stop = stop_args,
                        },
                    };
                    break;
                }
                if (file == null) {
                    l.rest = data;
                    if (self.trace) |trace| if (origin) |loc| try trace.record(a, base + result.items.len, loc, input.len - data.len, null);
                } else if (data.len != 0) {
                    // Whole-file expansion keeps multiline definitions together.
                    try result.appendSlice(a, try self.expandAt(io, a, data, depth + 1, start, child, &.{}, null));
                    if (!std.mem.endsWith(u8, data, "\n")) try result.append(a, '\n');
                }
                if (file != null) {
                    if (parent) |loc| {
                        const line = loc.line + std.mem.countScalar(u8, input[0 .. input.len - before.len], '\n');
                        if (self.trace) |trace| {
                            const return_line = if (!self.grap and !std.mem.endsWith(u8, input[0..resume_at], "\n")) line -| 1 else line;
                            if (trace.failure == null) try trace.record(a, base + result.items.len, origin.?, resume_at, return_line);
                        } else try loc.out.print(".lf {d} {s}\n", .{ line, loc.file });
                    }
                }
            } else if (self.map.get(word)) |text| {
                var slots: [grap_max_args]Str = undefined;
                const args = slots[0..if (self.grap) slots.len else pic_max_args];
                // picl reads one character past the name, popping finished
                // macro frames. In apply(show)(x), show takes (x) from
                // the caller even though its own expansion ends at show.
                const source = frame.remaining();
                const ahead = source.rest;
                const n = try arguments(source, args);
                const extra = if (source == &l) "" else ahead[0 .. ahead.len - source.rest.len];
                const here = base + result.items.len;
                var call: usize = 0;
                var local: Events = .empty;
                const first = input.len - before.len + ws;
                const last = input.len - l.rest.len;
                const invocation = if (extra.len == 0) input[first..last] else try std.mem.concat(a, u8, &.{ word, extra });
                var following = source.rest;
                if (self.events) |e| {
                    // Debug uses argument offsets within a contiguous call.
                    // The name and arguments can come from different frames.
                    if (extra.len != 0) {
                        var joined = Lexer{ .rest = invocation[word.len..] };
                        _ = try arguments(&joined, args);
                    }
                    try pending.emit(a, e, first, here);
                    // Bare identifiers look one character ahead, which
                    // may return to the calling source.
                    const raw = pending.take(last + @intFromBool(n == 0 or extra.len != 0));
                    for (raw) |*r| {
                        r.offset -= first;
                        if (r.kind == .resume_char or r.kind == .end_macro) following = r.text;
                    }
                    call = e.items.len;
                    try e.append(a, .{
                        .offset = here,
                        .kind = .call,
                        .text = invocation,
                        .body = text,
                        .args = try a.dupe(Str, args[0..n]),
                        .inputs = raw,
                        .following = following,
                    });
                }
                // A bare definition is pushed as a string. Only a
                // parenthesized call creates a frame for $1, $2, ...
                const sub = if (n == 0) text else try substitute(a, text, args[0..n], if (self.events != null) &local else null);
                if (self.events != null) {
                    if (n == 0) try local.append(a, .{ .offset = sub.len -| 1, .kind = .end_string });
                    try local.append(a, .{ .offset = sub.len, .kind = if (n == 0) .resume_char else .end_macro, .text = following });
                }
                if (history) |h| {
                    h.add(input[recorded .. input.len - l.rest.len]);
                    h.add(extra);
                }
                var event: ?usize = null;
                if (self.trace) |trace| {
                    const offset = input.len - l.rest.len;
                    try trace.calls.append(a, .{ .at = here, .name = invocation });
                    if (origin) |loc| {
                        if (loc.input.ptr == input.ptr) event = try trace.replace(a, here, loc, offset);
                    }
                }
                try result.appendSlice(a, try self.expandAt(io, a, sub, depth + 1, here, origin, local.items, &frame));
                // Nested calls may have consumed part of our own source.
                recorded = input.len - l.rest.len;
                if (self.events) |e| {
                    const end = base + result.items.len;
                    e.items[call].count = e.items.len - call;
                    e.items[call].end = end;
                }
                if (event) |index| {
                    const change = &self.trace.?.changes.items[index];
                    change.macro = if (n == 0) .bare else .call;
                    change.offset = input.len - l.rest.len;
                    change.replacement_end = base + result.items.len;
                }
                if (self.pause) |*pause| {
                    try pause.calls.append(a, .{ .rest = pause.tail, .events = pause.pending });
                    pause.pending = &.{};
                    pause.tail = l.rest;
                    break;
                }
            } else try result.appendSlice(a, word);
            if (result.items.len > 64 * 1024 * 1024) return error.ExpansionLimit;
        }
        if (history) |h| {
            if (self.trace.?.failure == null) h.add(input[recorded..if (self.pause != null) input.len - l.rest.len else input.len]);
        }
        if (self.events) |e| {
            if (self.pause) |*pause| {
                // Keep argument and return events with their suspended input
                // frame. A bare string pops just before its final byte.
                const consumed = input.len - l.rest.len;
                try pending.emit(a, e, consumed, base + result.items.len);
                pause.pending = pending.rest;
                for (pause.pending) |*event| event.offset -= consumed;
            } else try pending.emit(a, e, input.len + 1, base + result.items.len + 1);
        }
        return result.items;
    }
};
test "nested arguments in macro invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var defs = Definitions{};
    const result = try defs.expand(std.testing.io, arena.allocator(), "define sym @circle rad $1 at $2@\nsym(.1,(1,2))", 0);
    try std.testing.expectEqualStrings("\ncircle rad .1 at (1,2)", result);
}

test "copy thru preserves quoted fields and stops on the first field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var defs = Definitions{};
    const result = try defs.expand(std.testing.io, arena.allocator(),
        \\define mark @box $3 at $1,$2@
        \\copy until "done" thru mark
        \\1,2 "red, green"
        \\
        \\3 4 "quoted \"word\""
        \\done ignored
        \\circle
    , 0);
    try std.testing.expectEqualStrings("\nbox \"red, green\" at 1,2\nbox \"quoted \\\"word\\\"\" at 3,4\ncircle", result);
}

test "pic and grap store named and anonymous thru bodies with a single trailing newline" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var defs = Definitions{ .grap = true };
    _ = try defs.expand(t.io, a,
        \\define row {print $1}
        \\copy thru row until "stop"
        \\stop
        \\copy thru row until "stop"
        \\stop
        \\copy thru {print $1+1} until "stop"
        \\stop
    , 0);
    try t.expectEqualStrings("print $1\n", defs.map.get("row").?);
    try t.expectEqualStrings("print $1+1\n", defs.map.get("nameless").?);
    try t.expectEqualStrings("print 2\n print 3+1\n", try defs.expand(t.io, a, "row(2) nameless(3)", 0));

    var pic = Definitions{};
    _ = try pic.expand(t.io, a, "copy thru {box wid $1}\n2\n", 0);
    try t.expectEqualStrings("box wid $1\n", pic.map.get("nameless").?);
    try t.expectEqualStrings("box wid 3\n", try pic.expand(t.io, a, "nameless(3)", 0));
}
