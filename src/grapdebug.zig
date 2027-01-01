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
pending_newline: bool = false,
buffer_body: bool = false,
events: []const Expansion = &.{},
base: usize = 0,
macro_depth: usize = 0,
bodies: std.StringHashMapUnmanaged(Str) = .empty,
held: ?u8 = null,
body_end: ?struct { newline: usize, loop: bool, empty: bool, popped: bool = false } = null,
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
    for (defaults) |name| try d.lookup(name, true, false);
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
    for (defaults) |name| try d.symbol(name, .variable);
}
fn install(d: *Debug, name: Str, kind: Kind) !void {
    const def = kind == .definition;
    for (d.symbols.items) |s| if (std.mem.eql(u8, s.name, name)) return d.lookup(name, !def, true);
    for (defaults) |s| if (std.mem.eql(u8, s, name)) return d.lookup(name, !def, true);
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
pub fn delimited(d: *Debug, body: Str, label: Str) !void {
    const n = @intFromPtr(body.ptr) - @intFromPtr(d.rest.ptr) - 1;
    const end = n + body.len + 2;
    try d.scanPart(d.rest[0..n], d.rest[n..]);
    try d.scan("");
    try d.chars(d.rest[n..end]);
    const delim = d.rest[n];
    try d.out.print("delimstr {s} {c} <{s}> {c}\n", .{ label, delim, body, delim });
    d.rest = d.rest[end..];
}
fn earlier(_: void, a: Expansion, b: Expansion) bool {
    return a.offset < b.offset;
}
pub fn begin(d: *Debug, data: Str, events: []Expansion) void {
    d.rest = data;
    d.base = @intFromPtr(data.ptr);
    // A nested call may precede a later argument of its caller.
    std.mem.sort(Expansion, events, {}, earlier);
    d.events = events;
}
fn call(d: *Debug, raw: Str, body: Str, args: []const Str) !void {
    var l = Lexer{ .rest = raw };
    const name = l.take();
    const next = if (l.rest.len == 0) "\n" else l.rest[0..1];
    try d.chars(name);
    try d.look(next);
    try d.lookup(name, true, true);
    try d.popChar(next[0]);
    try d.look(next);
    if (next[0] != '(') return d.push("string", body);
    try d.popChar('(');
    try d.chars("(");
    for (args, 0..) |arg, i| {
        const separator: Str = if (i + 1 < args.len) "," else ")";
        try d.chars(arg);
        try d.look(separator);
        try d.popChar(separator[0]);
        try d.chars(separator);
    }
    d.macro_depth += 1;
    for (args, 1..) |arg, i| try d.out.print("arg {d}.{d} = <{s}>\n", .{ d.macro_depth, i, arg });
    try d.push("macro", body);
}
fn transitions(d: *Debug, pos: usize) anyerror!void {
    while (d.events.len > 0 and d.base + d.events[0].offset == pos) {
        const event = d.events[0];
        d.events = d.events[1..];
        switch (event.kind) {
            .definition => try d.scan(event.text),
            .call => try d.call(event.text, event.body, event.args),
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
            if (pos == end.newline - @intFromBool(!end.empty) and !end.popped) {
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
        if (ch == '#' or std.mem.startsWith(u8, start, "pic ") or std.mem.startsWith(u8, start, "graph ")) {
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
        try d.look("\n");
        d.pending_newline = true;
    }
}
