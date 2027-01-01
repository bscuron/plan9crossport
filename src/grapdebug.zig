//! grap -d traces the original lexer's one-character lookahead and
//! source stack. The parser itself uses slices and needs neither.
const std = @import("std");
const Lexer = @import("pic/layout.zig").Lexer;
const Str = []const u8;
const Debug = @This();
const Expansion = @import("pic/expand.zig").Expansion;

out: *std.Io.Writer,
alloc: std.mem.Allocator,
depth: usize = 0,
rest: Str = "",
terminator: Str = "",
thru_terminator: bool = false,
pending_newline: bool = false,
buffer_body: bool = false,
events: []const Expansion = &.{},
base: usize = 0,
macro_depth: usize = 0,
bodies: std.AutoHashMapUnmanaged(usize, Body) = .empty,
held: ?u8 = null,
body_end: ?struct { newline: usize, last: usize, loop: bool, popped: bool = false } = null,
statement_end: ?usize = null,
symbols: std.ArrayList(Symbol) = .empty,

// Token numbers printed by the original yacc grammar.
pub const Kind = enum(u16) { coord = 57405, variable = 57406, definition = 57407 };
const Symbol = struct { name: Str, kind: Kind };
const defaults = [_]Str{ "frameht", "framewid", "ticklen", "slop" };

pub fn lookup(d: *Debug, name: Str, install_name: bool, found: bool) !void {
    try d.out.print("lookup({s},{d}) = {d}\n", .{ name, @intFromBool(install_name), @intFromBool(found) });
}
pub fn initDefaults(d: *Debug) !void {
    for (defaults) |name| try d.install(name, .variable);
}
pub fn symbol(d: *Debug, name: Str, kind: Kind) !void {
    try d.out.print("print: name = <{s}>, type = {d}\n", .{ name, @backingInt(kind) });
}
pub fn printSymbols(d: *Debug) !void {
    var i = d.symbols.items.len;
    while (i > 0) {
        i -= 1;
        const s = d.symbols.items[i];
        try d.symbol(s.name, s.kind);
    }
    d.resetSymbols();
}
// print.c reset() prepends each surviving variable and definition to
// a fresh list after printing a graph and again at each .G1.
pub fn resetSymbols(d: *Debug) void {
    std.mem.reverse(Symbol, d.symbols.items);
}
fn install(d: *Debug, name: Str, kind: Kind) !void {
    const def = kind == .definition;
    for (d.symbols.items) |s| if (std.mem.eql(u8, s.name, name)) return d.lookup(name, !def, true);
    if (def) try d.lookup(name, false, false);
    try d.lookup(name, true, false);
    try d.symbols.append(d.alloc, .{ .name = name, .kind = kind });
}
pub fn push(d: *Debug, kind: Str, text: Str) !void {
    d.depth += 1;
    try d.out.print("\n{d:>3} push {s} ", .{ d.depth, kind });
    if (std.mem.eql(u8, kind, "file")) try d.out.print("{s}\n", .{text}) else try d.out.print("<{s}>\n", .{text});
}
pub fn pop(d: *Debug, kind: Str) !void {
    try d.out.print("{d:>3} pop {s}\n", .{ d.depth, kind });
    d.depth -= 1;
}
pub fn newline(d: *Debug) !void {
    try d.push("char", "\n");
    try d.popChar('\n');
    try d.chars("\n");
}
const Body = struct {
    source: Str,
    expanded: Str,
    events: []const Expansion,
    literal: []const Expansion,
    offset: usize,
    last: usize,
};
// The original lexer reads delimited text literally. Keep the enclosed
// calls for the selected branch or for each repetition of the loop.
fn capture(d: *Debug, body: Str) !Body {
    const start = @intFromPtr(body.ptr) - d.base;
    const end = start + body.len;
    const key = @intFromPtr(body.ptr);
    if (d.bodies.get(key)) |cached| {
        d.events = d.events[cached.events.len..];
        return cached;
    }
    const expanded = try std.mem.concat(d.alloc, u8, &.{ body, "\n" });
    var last = @intFromPtr(expanded.ptr) + (body.len -| 1);
    var text: std.ArrayList(u8) = .empty;
    var replay: std.ArrayList(Expansion) = .empty;
    var literal: std.ArrayList(Expansion) = .empty;
    var cursor = start;
    var count: usize = 0;
    while (count < d.events.len) {
        const e = d.events[count];
        if (e.offset < cursor or e.offset >= end or e.count > d.events.len - count) break;
        if (e.kind != .call and e.kind != .definition) break;
        if (e.kind == .call and e.end > end) break;
        try text.appendSlice(d.alloc, body[cursor - start .. e.offset - start]);
        const index = replay.items.len;
        try replay.appendSlice(d.alloc, d.events[count..][0..e.count]);
        // Substitutions in a macro that supplies the delimiters occur
        // while collecting the text, even for a branch that isn't taken.
        for (e.inputs) |input| {
            var item = input;
            item.offset += text.items.len;
            try literal.append(d.alloc, item);
        }
        replay.items[index].inputs = &.{};
        try text.appendSlice(d.alloc, e.text);
        // A final bare name reads the synthetic newline, or its preceding
        // space, as lookahead before pushing the replacement string.
        if (e.kind == .call and e.args.len == 0 and e.end + 1 >= end) {
            const tail = expanded[e.end - start ..];
            replay.items[index].following = tail;
            const exit = &replay.items[replay.items.len - 1];
            if (exit.kind == .resume_char) exit.text = tail;
        }
        cursor = if (e.kind == .call) e.end else e.offset;
        if (cursor == end) last = @intFromPtr(e.text.ptr) + e.text.len - 1;
        count += e.count;
    }
    if (count != 0) try text.appendSlice(d.alloc, body[cursor - start ..]);
    const result = Body{ .source = if (count == 0) body else text.items, .expanded = expanded, .events = replay.items, .literal = literal.items, .offset = start, .last = last };
    d.events = d.events[count..];
    try d.bodies.put(d.alloc, key, result);
    return result;
}
pub fn delimited(d: *Debug, body: Str, label: Str) !Str {
    const n = @intFromPtr(body.ptr) - @intFromPtr(d.rest.ptr) - 1;
    const end = n + body.len + 2;
    try d.scanPart(d.rest[0..n], d.rest[n..]);
    try d.scan("");
    try d.chars(d.rest[n..][0..1]);
    const part = try d.capture(body);
    if (part.literal.len != 0) {
        const rest = d.events;
        const base = d.base;
        defer {
            d.events = rest;
            d.base = base;
        }
        d.base = @intFromPtr(part.source.ptr);
        d.events = part.literal;
        try d.chars(part.source);
    } else try d.chars(part.source);
    try d.chars(d.rest[end - 1 .. end]);
    const delim = d.rest[n];
    try d.out.print("delimstr {s} {c} <{s}> {c}\n", .{ label, delim, part.source, delim });
    d.rest = d.rest[end..];
    return part.source;
}
pub fn begin(d: *Debug, data: Str, events: []Expansion) void {
    d.rest = data;
    d.base = @intFromPtr(data.ptr);
    d.events = events;
}
// Deferred bodies are expanded in chunks. Map their synthetic newline
// and last character to the buffer the scanner actually visits. Definition
// and macro events still point into the original, unexpanded input.
pub fn mapBodyEnd(d: *Debug, input: Str, consumed: usize) void {
    const end = if (d.body_end) |*e| e else return;
    const pos = @intFromPtr(input.ptr);
    if (end.last -% pos < consumed) {
        for (d.events) |event| {
            if (event.kind != .definition and event.kind != .call) continue;
            if (end.last -% @intFromPtr(event.text.ptr) >= event.text.len) continue;
            // A final bare name consumes the original synthetic newline
            // as lookahead before pushing its replacement.
            if (event.kind == .call and event.args.len == 0 and @intFromPtr(event.following.ptr) == end.newline) return;
            break;
        } else end.last = d.base + (d.rest.len -| (pos + consumed - end.last));
    }
    if (end.newline -% pos < consumed and d.rest.len != 0) end.newline = d.base + d.rest.len - 1;
}
fn call(d: *Debug, event: Expansion) !void {
    const raw = event.text;
    const body = event.body;
    const args = event.args;
    const saved = d.events;
    const base = d.base;
    defer {
        d.base = base;
        d.events = saved;
    }
    d.events = event.inputs;
    d.base = @intFromPtr(raw.ptr);
    var l = Lexer{ .rest = raw };
    const name = l.take();
    const next = if (l.rest.len != 0) l.rest[0..1] else if (event.following.len != 0) event.following[0..1] else "\n";
    try d.chars(name);
    try d.transitions(d.base + name.len);
    try d.look(next);
    try d.lookup(name, true, true);
    try d.popChar(next[0]);
    try d.look(next);
    if (next[0] != '(') return d.push("string", body);
    try d.popChar('(');
    try d.chars("(");
    for (args) |arg| {
        const at = @intFromPtr(arg.ptr) - d.base + arg.len;
        const separator = raw[at..][0..1];
        try d.chars(arg);
        try d.look(separator);
        try d.popChar(separator[0]);
        try d.chars(separator);
    }
    d.macro_depth += 1;
    for (args, 1..) |arg, i| try d.out.print("arg {d}.{d} = <{s}>\n", .{ d.macro_depth, i, arg });
    try d.push("macro", body);
}
pub fn endCall(d: *Debug, args: bool, following: Str) !void {
    if (args) {
        try d.pop("macro");
        d.macro_depth -= 1;
    } else {
        try d.pop("string");
        try d.popChar(if (following.len != 0) following[0] else '\n');
    }
}
fn transitions(d: *Debug, pos: usize) anyerror!void {
    while (d.events.len > 0 and d.base + d.events[0].offset == pos) {
        const event = d.events[0];
        d.events = d.events[1..];
        switch (event.kind) {
            .definition => try d.scan(event.text),
            .call => try d.call(event),
            .argument => try d.push("string", event.text),
            .end_string => try d.pop("string"),
            .resume_char => try d.popChar(if (event.text.len != 0) event.text[0] else '\n'),
            .end_macro => {
                try d.pop("macro");
                d.macro_depth -= 1;
            },
        }
    }
}
pub fn chars(d: *Debug, text: Str) !void {
    for (text, 0..) |ch, i| {
        if (d.events.len != 0) try d.transitions(@intFromPtr(text.ptr) + i);
        if (d.body_end) |end| {
            const pos = @intFromPtr(text.ptr) + i;
            if (pos == end.last and !end.popped) {
                try d.pop("string");
                d.body_end.?.popped = true;
            }
            if (pos == end.newline) {
                if (!end.loop) {
                    try d.pop("free");
                    try d.popChar('\n');
                }
                d.body_end = null;
            }
        }
        try d.out.print(" <{c}>", .{ch});
    }
}
fn look(d: *Debug, ch: Str) !void {
    try d.chars(ch);
    try d.push("char", ch);
}
fn popChar(d: *Debug, ch: u8) !void {
    try d.out.print("{d:>3} pop char <{c}>\n", .{ d.depth, ch });
    d.depth -= 1;
}
pub fn resumeGraph(d: *Debug) !void {
    if (!d.pending_newline) return;
    d.pending_newline = false;
    try d.popChar('\n');
    try d.chars("\n");
}
pub fn string(d: *Debug, source: Str) !void {
    try d.scan(source[0 .. source.len - 1]);
    try d.pop("string");
    try d.chars("\n");
}
fn definition(d: *Debug, l: *Lexer) !void {
    const start = l.rest;
    const name = l.take();
    if (name.len == 0) return d.chars(start);
    const space = start.len - l.rest.len - name.len;
    try d.chars(start[0..space]);
    try d.look(name[0..1]);
    try d.popChar(name[0]);
    try d.chars(name);
    if (l.rest.len == 0) return;
    try d.look(l.rest[0..1]);
    try d.popChar(l.rest[0]);
    const before = l.rest;
    const body = @import("pic/expand.zig").body(l) catch {
        l.rest = "";
        return d.chars(before);
    };
    const delim = std.mem.trimStart(u8, before, " \t\r")[0];
    try d.chars(before[0 .. before.len - l.rest.len]);
    try d.out.print("delimstr definition {c} <{s}> {c}\n", .{ delim, body, delim });
    try d.install(name, .definition);
    try d.out.print("installing {s} as \x60{s}'\n", .{ name, body });
}
fn keyword(word: Str) bool {
    const words = "line arrow circle frame tick ticks grid grids gridline gridlines coord coords log exp sin cos atan2 sqrt rand max min int print sprintf pic graph for do copy include thru through until if then else next draw new plot label labels x y top bot bottom left right up down across height ht wid width rad radius invis dotted dashed solid ljust rjust above below size from to by step at with in out off sh";
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |s| if (std.mem.eql(u8, s, word)) return true;
    return false;
}
// In string mode grapl recognizes escaped quotes and backslashes.
// For any other escape it reads and pushes back the second byte.
fn stringChars(d: *Debug, text: Str) !void {
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, text, start, '\\')) |slash| {
        const next = slash + 1;
        if (next == text.len) break;
        try d.chars(text[start..next]);
        if (text[next] != '\\' and text[next] != '"') {
            try d.look(text[next..][0..1]);
            try d.popChar(text[next]);
        }
        try d.chars(text[next..][0..1]);
        start = next + 1;
    }
    try d.chars(text[start..]);
}
pub fn scan(d: *Debug, text: Str) !void {
    try d.scanPart(text, "");
}
// A lexer token can be followed by a parser reduction before the
// original scanner pops its lookahead character. Keep that character
// pending until the next token.
fn scanPart(d: *Debug, text: Str, tail: Str) !void {
    if (d.held) |ch| {
        try d.popChar(ch);
        d.held = null;
    }
    var l = Lexer{ .rest = text };
    while (l.rest.len != 0) {
        const start = l.rest;
        const ch = start[0];
        if (ch == '#' or std.mem.startsWith(u8, start, "pic ") or std.mem.startsWith(u8, start, "graph ") or std.mem.startsWith(u8, start, "graph\t")) {
            const line = std.mem.sliceTo(start, '\n');
            try d.chars(line);
            l.rest = start[line.len..];
            if (l.rest.len != 0) {
                try d.look(l.rest[0..1]);
                try d.popChar('\n');
            }
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            try d.chars(start[0..1]);
            l.rest = start[1..];
            continue;
        }
        const token = l.take();
        if (ch == '"') {
            try d.stringChars(token);
            continue;
        }
        try d.chars(start[0 .. start.len - l.rest.len]);
        if (std.mem.eql(u8, token, "define")) {
            try d.definition(&l);
            continue;
        }
        const identifier = std.ascii.isAlphabetic(ch) or ch == '_';
        const next = if (l.rest.len != 0) l.rest else tail;
        if (next.len != 0 and (identifier or std.ascii.isDigit(ch) or (token.len == 1 and std.mem.findScalar(u8, ".=<>!&|", ch) != null) or ch == '.')) {
            try d.look(next[0..1]);
            if (identifier and !std.ascii.isUpper(ch) and !keyword(token)) try d.install(token, .variable);
            if (l.rest.len == 0) d.held = next[0] else try d.popChar(next[0]);
        }
    }
}
pub fn advance(d: *Debug, input: Lexer, lookahead: bool) !void {
    const end = d.statement_end orelse return;
    var l = input;
    if (lookahead and l.take().len == 0) return d.through(end);
    const pos = @intFromPtr(l.rest.ptr);
    const start = @intFromPtr(d.rest.ptr);
    if (pos <= start or pos > start + d.rest.len) return;
    const n = pos - start;
    try d.scanPart(d.rest[0..n], d.rest[n..]);
    d.rest = d.rest[n..];
}
pub fn graphLine(d: *Debug, rest: Str) !void {
    try d.through(rest.len);
    // The graph reduction flushes its predecessor before the scanner
    // retrieves the newline pushed back by the GRAPH rule.
    if (rest.len != 0) {
        try d.look(rest[0..1]);
        d.held = rest[0];
    }
}
pub fn endStatement(d: *Debug) !void {
    if (d.statement_end) |end| try d.through(end);
    d.statement_end = null;
}
pub fn through(d: *Debug, remaining: usize) !void {
    if (remaining >= d.rest.len) return;
    try d.scan(d.rest[0 .. d.rest.len - remaining]);
    d.rest = d.rest[d.rest.len - remaining ..];
}
pub fn finish(d: *Debug) !void {
    try d.through(0);
    if (d.terminator.len != 0) {
        try d.chars(d.terminator);
        if (d.thru_terminator) {
            try d.pop("string");
            d.thru_terminator = false;
        }
        try d.look("\n");
        d.pending_newline = true;
    }
}

// In thru mode the scanner looks up the template name without installing
// a variable. An anonymous body pushes its delimiter back for delimstr.
pub fn copyHeader(d: *Debug, header: Str, template: ?Str) !void {
    const text = template orelse return d.scan(header);
    var l = Lexer{ .rest = header };
    while (l.rest.len != 0) {
        const word = l.take();
        if (word.len == 0) break;
        if (!std.mem.eql(u8, word, "thru") and !std.mem.eql(u8, word, "through")) continue;
        const raw = std.mem.trimStart(u8, l.rest, " \t\r");
        if (raw.len == 0) break;
        try d.scan(header[0 .. header.len - raw.len]);
        try d.look(raw[0..1]);
        try d.popChar(raw[0]);
        if (std.ascii.isAlphabetic(raw[0]) or raw[0] == '_') {
            const name = l.take();
            try d.chars(name);
            if (l.rest.len != 0) try d.look(l.rest[0..1]);
            try d.lookup(name, false, true);
            if (l.rest.len != 0) try d.popChar(l.rest[0]);
        } else {
            const delim = raw[0..1];
            const body = try @import("pic/expand.zig").body(&l);
            try d.chars(delim);
            try d.lookup(delim, false, false);
            try d.push("string", delim);
            try d.pop("string");
            try d.chars(raw[0 .. raw.len - l.rest.len]);
            try d.out.print("delimstr thru body {s} <{s}> {s}\n", .{ delim, body, delim });
            var found = false;
            for (d.symbols.items) |symbol_entry| {
                if (std.mem.eql(u8, symbol_entry.name, "nameless")) found = true;
            }
            try d.lookup("nameless", true, found);
            if (!found) try d.symbols.append(d.alloc, .{ .name = "nameless", .kind = .definition });
            try d.out.print("installing nameless as \x60{s}'\n", .{text});
        }
        return d.scan(l.rest);
    }
    return d.scan(header);
}
pub fn thruArgs(d: *Debug, args: []const Str) !void {
    for (args, 1..) |arg, i| try d.out.print("arg {d}.{d} = <{s}>\n", .{ d.macro_depth + 1, i, arg });
}
pub fn thruRow(d: *Debug, text: Str, args: []const Str) !void {
    try d.thruArgs(args);
    d.depth += 1;
    try d.out.print("\n{d:>3} push thru\n", .{d.depth});
    if (args.len == 0) return;
    try d.out.print("do_thru pushing back <{s}>\n", .{text});
    try d.push("macro", text);
    d.macro_depth += 1;
}
pub fn thruReturn(d: *Debug, blank: bool) !void {
    if (!blank) {
        try d.pop("macro");
        d.macro_depth -= 1;
    }
    try d.pop("thru");
    try d.chars("\n");
}
pub fn copyEnd(d: *Debug, file: bool, thru: bool, stop: []const Str, tail: Str) !void {
    if (file) {
        try d.pop("file");
        if (thru and stop.len == 0) {
            const ch = if (tail.len != 0) tail[0] else '.';
            try d.push("char", &.{ch});
            try d.popChar(ch);
        }
    } else if (thru and stop.len == 0 and d.terminator.len != 0) {
        try d.thruArgs(&.{d.terminator});
        try d.push("string", "\n.G2\n");
        try d.chars("\n");
        d.thru_terminator = true;
    }
}
