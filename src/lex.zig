// Lex grammar reader and C scanner generator. The pattern compiler is shared
// with libregexp. Scanner programs keep byte-oriented transitions as in lex.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const regex = @import("regexp.zig");

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn has(s: Str, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}
fn literal(w: *Io.Writer, c: u8) !void {
    if (has("\\^$[]().*?+|-", c)) try w.writeByte('\\');
    try @import("utf.zig").write(w, c);
}
fn escaped(s: *Str) !u8 {
    if (s.len == 0) return error.MissingEscape;
    const c = s.*[0];
    s.* = s.*[1..];
    if (c >= '0' and c <= '7') {
        var n: u8 = c - '0';
        for (0..2) |_| {
            if (s.len == 0 or s.*[0] < '0' or s.*[0] > '7') break;
            n = n *% 8 +% (s.*[0] - '0');
            s.* = s.*[1..];
        }
        return n;
    }
    return switch (c) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'b' => 8,
        'f' => 12,
        'a' => 7,
        else => c,
    };
}
const Rule = struct { re: regex.Regex, start: usize, states: u64, bol: bool, trailing: bool, action: Str };
// Track braces while ignoring C strings and block comments.
pub const Braces = struct {
    depth: i32 = 0,
    comment: bool = false,
    quote: u8 = 0,
    pub fn scan(b: *Braces, s: Str) ?usize {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (b.comment) {
                if (starts(s[i..], "*/")) {
                    b.comment = false;
                    i += 1;
                }
                continue;
            }
            if (b.quote != 0) {
                if (c == '\\') i += 1 else if (c == b.quote) b.quote = 0;
                continue;
            }
            if (starts(s[i..], "//")) break;
            if (starts(s[i..], "/*")) {
                b.comment = true;
                i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                b.quote = c;
                continue;
            }
            if (c == '{') b.depth += 1;
            if (c == '}') {
                b.depth -= 1;
                if (b.depth == 0) return i;
            }
        }
        return null;
    }
};
const Generator = struct {
    a: Allocator,
    defs: std.StringHashMapUnmanaged(Str) = .empty,
    states: std.StringHashMapUnmanaged(u6) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    nodes: usize = 0,
    fn translate(g: *Generator, w: *Io.Writer.Allocating, input: Str, boundary: *?usize, depth: u8) anyerror!void {
        if (depth >= 32) return error.RecursiveDefinition;
        var s = input;
        var cls = false;
        var quote = false;
        var last: usize = 0;
        var groups: [128]usize = undefined;
        var group: usize = 0;
        while (s.len > 0) {
            if (w.written().len > 1024 * 1024) return error.PatternTooLarge;
            const c = s[0];
            s = s[1..];
            if (c == '"' and !cls) {
                quote = !quote;
                continue;
            }
            if (!cls and !quote and c == '/') {
                if (boundary.* != null or group != 0 or depth > 0) return error.InvalidTrailingContext;
                boundary.* = w.written().len;
                continue;
            }
            if (!cls and !quote and c == '{' and s.len > 0) {
                const close = std.mem.findScalar(u8, s, '}') orelse return error.BadDefinition;
                const key = s[0..close];
                s = s[close + 1 ..];
                if (g.defs.get(key)) |definition| {
                    last = w.written().len;
                    try w.writer.writeByte('(');
                    try g.translate(w, definition, boundary, depth + 1);
                    try w.writer.writeByte(')');
                } else {
                    var range = std.mem.splitScalar(u8, key, ',');
                    const min = try std.fmt.parseInt(usize, range.next().?, 10);
                    const top = range.next();
                    const max = if (top) |v| if (v.len == 0) min +| 1 else try std.fmt.parseInt(usize, v, 10) else min;
                    if (max > 1024 or max < min or max == 0) return error.InvalidRepetition;
                    const atom = try g.a.dupe(u8, w.written()[last..]);
                    if (atom.len == 0 or max * atom.len > 1024 * 1024) return error.InvalidRepetition;
                    for (0..max) |n| {
                        if (n != 0) try w.writer.writeAll(atom);
                        if (n >= min) try w.writer.writeByte(if (top != null and top.?.len == 0) '*' else '?');
                    }
                }
                continue;
            }
            if (!cls) last = w.written().len;
            if (c == '\\') {
                try literal(&w.writer, try escaped(&s));
                continue;
            }
            if (quote) {
                try literal(&w.writer, c);
                continue;
            }
            if (cls) {
                if (c == ']') cls = false;
                if (c == '-' and (starts(s, "]") or std.mem.endsWith(u8, w.written(), "[") or std.mem.endsWith(u8, w.written(), "[^"))) try w.writer.writeByte('\\');
                try @import("utf.zig").write(&w.writer, c);
                continue;
            }
            if (c == '[') cls = true;
            if (c == '(') {
                if (group == groups.len) return error.TooManyGroups;
                groups[group] = last;
                group += 1;
            }
            if (c == ')' and group > 0) {
                group -= 1;
                last = groups[group];
            }
            if (c == '$' and s.len == 0) {
                if (boundary.* == null) boundary.* = w.written().len;
                try w.writer.writeByte('\n');
                continue;
            }
            if (c == '^' or c == '$') try w.writer.writeByte('\\');
            try @import("utf.zig").write(&w.writer, c);
        }
        if (quote or cls) return error.InvalidPattern;
    }
    fn rule(g: *Generator, pattern: Str, action: Str) !void {
        var s = pattern;
        var mask: u64 = std.math.maxInt(u64);
        if (starts(s, "<")) {
            const end = std.mem.findScalar(u8, s, '>') orelse return error.UnknownState;
            var keys = std.mem.tokenizeScalar(u8, s[1..end], ',');
            mask = 0;
            while (keys.next()) |key| mask |= @as(u64, 1) << (g.states.get(key) orelse return error.UnknownState);
            s = s[end + 1 ..];
        }
        const bol = starts(s, "^");
        if (bol) s = s[1..];
        var pattern_out = Io.Writer.Allocating.init(g.a);
        var boundary: ?usize = null;
        try g.translate(&pattern_out, s, &boundary, 0);
        const translated = pattern_out.written();
        // The outer capture closes exactly at the head/context boundary.
        const expression = if (boundary) |cut| try std.mem.concat(g.a, u8, &.{ "(", translated[0..cut], ")(", translated[cut..], ")" }) else translated;
        const re = try regex.compile(g.a, expression, .{});
        try g.rules.append(g.a, .{ .re = re, .states = mask, .start = g.nodes, .bol = bol, .trailing = boundary != null, .action = action });
        g.nodes += re.code.items.len;
        if (g.nodes > 100000) return error.ScannerTooLarge;
    }
    fn tables(g: *Generator, w: *Io.Writer) !void {
        try w.print("#define YY_NODES {d}\n#define YY_RULES {d}\n", .{ g.nodes, g.rules.items.len });
        try w.writeAll("static const struct yyentry {int pc, bol; unsigned long long mask;} yyentries[] = {\n");
        for (g.rules.items) |r| try w.print("{{{d},{d},0x{x}ULL}},\n", .{ r.start + r.re.start, @intFromBool(r.bol), r.states });
        try w.writeAll("};\nstatic const struct yynode {int next, branch; unsigned char bits[32];} yynodes[] = {\n");
        for (g.rules.items, 1..) |r, id| {
            for (r.re.code.items) |inst| {
                switch (inst.op) {
                    .accept => try w.print("{{-{d},-1,{{0}}}},\n", .{id}),
                    .split => |alt| try w.print("{{{d},{d},{{0}}}},\n", .{ r.start + inst.next, r.start + alt }),
                    .close => |group| {
                        if (r.trailing and group == 1) try w.print("{{{d},-2,{{0}}}},\n", .{r.start + inst.next}) else try w.print("{{{d},{d},{{0}}}},\n", .{ r.start + inst.next, r.start + inst.next });
                    },
                    .jump, .open => try w.print("{{{d},{d},{{0}}}},\n", .{ r.start + inst.next, r.start + inst.next }),
                    else => {
                        var bits: [32]u8 = @splat(0);
                        for (0..256) |c| {
                            const ok = switch (inst.op) {
                                .char => |ch| ch == c,
                                .dot => c != '\n',
                                .class => |cl| blk: {
                                    for (r.re.ranges.items[cl.start..cl.end]) |range| if (c >= range.lo and c <= range.hi) break :blk !cl.negated;
                                    break :blk cl.negated;
                                },
                                else => return error.UnsupportedPattern,
                            };
                            if (ok) bits[c / 8] |= @as(u8, 1) << @intCast(c % 8);
                        }
                        try w.print("{{{d},-1,{{", .{r.start + inst.next});
                        for (bits) |v| try w.print("{d},", .{v});
                        try w.writeAll("}},\n");
                    },
                }
            }
        }
        try w.writeAll("};\n");
    }
    fn generate(g: *Generator, input: Str, w: *Io.Writer, nine: bool) !void {
        var lines = std.mem.splitScalar(u8, input, '\n');
        if (nine) try w.writeAll("#include <u.h>\n#include <libc.h>\n");
        try w.writeAll(preamble);
        try g.states.put(g.a, "INITIAL", 0);
        var embedded = false;
        var section: u8 = 0;
        var local = Io.Writer.Allocating.init(g.a);
        var trailer = Io.Writer.Allocating.init(g.a);
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (section == 2) {
                try trailer.writer.print("{s}\n", .{line});
                continue;
            }
            if (starts(line, "%{")) {
                embedded = true;
                continue;
            }
            if (starts(line, "%}")) {
                embedded = false;
                continue;
            }
            if (embedded) {
                try w.print("{s}\n", .{line});
                continue;
            }
            if (starts(line, "%%")) {
                section += 1;
                continue;
            }
            if (line.len == 0) continue;
            if (has(" \t", line[0])) {
                const target = if (section == 0) w else &local.writer;
                try target.print("{s}\n", .{line});
                continue;
            }
            if (section == 0) {
                if (starts(line, "%s") or starts(line, "%S")) {
                    var states = std.mem.tokenizeAny(u8, line, " \t,");
                    _ = states.next();
                    while (states.next()) |key| {
                        if (g.states.count() >= 64) return error.TooManyStates;
                        const id: u6 = @intCast(g.states.count());
                        try g.states.put(g.a, key, id);
                        try w.print("#define {s} {d}\n", .{ key, id });
                    }
                } else if (line[0] != '%') {
                    const n = std.mem.findAny(u8, line, " \t") orelse return error.MissingDefinition;
                    try g.defs.put(g.a, line[0..n], std.mem.trim(u8, line[n..], " \t"));
                }
                continue;
            }
            var quote = false;
            var cls = false;
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                const c = line[i];
                if (c == '\\' and i + 1 < line.len) {
                    i += 1;
                    continue;
                }
                if (!cls and c == '"') quote = !quote;
                if (!quote and c == '[') cls = true;
                if (!quote and c == ']') cls = false;
                if (!cls and !quote and has(" \t", c)) break;
            }
            var action = std.mem.trim(u8, line[i..], " \t");
            if (starts(action, "{")) {
                var braces = Braces{};
                if (braces.scan(action) == null) {
                    var more = Io.Writer.Allocating.init(g.a);
                    try more.writer.writeAll(action);
                    while (lines.next()) |part| {
                        try more.writer.print("\n{s}", .{part});
                        if (braces.scan(part) != null) break;
                    } else return error.IncompleteAction;
                    action = more.written();
                }
            }
            try g.rule(line[0..i], action);
        }
        if (g.rules.items.len == 0) return error.NoRules;
        try g.tables(w);
        if (std.mem.find(u8, input, "yywrap") == null) try w.writeAll("#define yywrap() 1\n");
        try w.writeAll(scanner_start);
        try w.writeAll(local.written());
        try w.writeAll(scanner_loop);
        for (g.rules.items, 1..) |r, id| {
            try w.print("case {d}:\n", .{id});
            if (eq(r.action, "|")) continue;
            try w.print("{s}\nbreak;\n", .{r.action});
        }
        try w.writeAll(scanner_end);
        try w.writeAll(trailer.written());
    }
};
const preamble =
    \\#include <stdio.h>
    \\#include <string.h>
    \\#ifndef YYLMAX
    \\#define YYLMAX 8192
    \\#endif
    \\#define INITIAL 0
    \\static int yysvec[65], *yybgin=yysvec+1;
    \\#define BEGIN yybgin = yysvec + 1 +
    \\#define YYSTATE ((int)(yybgin-yysvec-1))
    \\#define ECHO fwrite(yytext,1,yyleng,yyout)
    \\#define yymore() (yy_more=1)
    \\#define REJECT goto yy_reject
    \\#define NLSTATE (yyprevious='\n')
    \\FILE *yyin, *yyout;
    \\char yytext[YYLMAX+1];
    \\int yyleng, yylineno=1, yyprevious='\n';
    \\static int yy_more, yy_push;
    \\static unsigned char yy_saved[YYLMAX];
    \\int yywrap(void);
    \\static int yy_input(void) {
    \\    int ch=yy_push ? yy_saved[--yy_push] : fgetc(yyin);
    \\    if(ch=='\n') yylineno++;
    \\    return ch;
    \\}
    \\static void yy_unput(int ch) {
    \\    if(ch==EOF || yy_push>=YYLMAX) return;
    \\    if(ch=='\n') yylineno--;
    \\    yy_saved[yy_push++]=(unsigned char)ch;
    \\}
    \\#define input() yy_input()
    \\#define unput(c) yy_unput(c)
    \\
;
const scanner_start =
    \\/* After the user declarations, which can replace input and unput. */
    \\static void yyless(int n) {
    \\    if(n<0 || n>yyleng) return;
    \\    while(yyleng>n) unput((unsigned char)yytext[--yyleng]);
    \\    yytext[n]=0;
    \\    if(n) yyprevious=(unsigned char)yytext[n-1];
    \\}
    \\
    \\/* yy_tag[pc] is 0 for inactive, 1 before trailing context, and
    \\ * 2+head length after the context marker. Prefer the longest head
    \\ * when alternative paths meet at the same instruction. */
    \\static int yy_tag[YY_NODES];
    \\static int yy_closure(int *set, int *tags, int count) {
    \\    int i,n=0,again;
    \\    memset(yy_tag,0,sizeof yy_tag);
    \\    for(i=0;i<count;i++) {
    \\        int pc=set[i];
    \\        if(!yy_tag[pc]) set[n++]=pc;
    \\        if(tags[i]>yy_tag[pc]) yy_tag[pc]=tags[i];
    \\    }
    \\    do {
    \\        again=0;
    \\        for(i=0;i<n;i++) {
    \\            const struct yynode *p=&yynodes[set[i]];
    \\            int target,tag,j;
    \\            if(p->next<0 || p->branch==-1) continue;
    \\            tag=p->branch==-2 ? yyleng+2 : yy_tag[set[i]];
    \\            for(j=0;j<(p->branch==-2 ? 1 : 2);j++) {
    \\                target=j ? p->branch : p->next;
    \\                if(yy_tag[target]>=tag) continue;
    \\                if(!yy_tag[target]) set[n++]=target;
    \\                else again=1;
    \\                yy_tag[target]=tag;
    \\            }
    \\        }
    \\    } while(again);
    \\    return n;
    \\}
    \\int yylex(void) {
    \\    static int yy_a[YY_NODES],yy_b[YY_NODES];
    \\    int yy_i,yy_ch,yy_n,yy_m,yy_best,yy_end,yy_base;
    \\    int yy_limit,yy_skipped,yy_full,yy_prev,yy_mode;
    \\    if(!yyin) yyin=stdin;
    \\    if(!yyout) yyout=stdout;
    \\
;
const scanner_loop =
    \\    for(;;) {
    \\        yy_base=yy_more ? yyleng : 0;
    \\        yy_limit=YYLMAX+1; yy_skipped=0;
    \\        yy_prev=yyprevious; yy_mode=YYSTATE;
    \\yy_retry:
    \\        yyleng=yy_base; yy_more=0; yy_n=0;
    \\        for(yy_i=0;yy_i<YY_RULES;yy_i++) {
    \\            const struct yyentry *r=&yyentries[yy_i];
    \\            if((r->mask & (1ULL << (yy_mode&63))) && (!r->bol || yy_prev=='\n')) {
    \\                yy_b[yy_n]=1; yy_a[yy_n++]=r->pc;
    \\            }
    \\        }
    \\        yy_best=0; yy_end=yy_base+1; yy_full=yy_base;
    \\        for(;;) {
    \\            yy_n=yy_closure(yy_a,yy_b,yy_n);
    \\            for(yy_i=0;yy_i<yy_n;yy_i++) {
    \\                int pc=yy_a[yy_i],id=-yynodes[pc].next;
    \\                int end=yy_tag[pc]==1 ? yyleng : yy_tag[pc]-2;
    \\                if(id<=0 || end<=yy_base) continue;
    \\                if(yyleng==yy_limit && id<=yy_skipped) continue;
    \\                if(yyleng>yy_full || id<yy_best) {
    \\                    yy_best=id; yy_end=end; yy_full=yyleng;
    \\                }
    \\            }
    \\            if((!yy_n && yyleng>yy_base) || yyleng==yy_limit) break;
    \\            if(yyleng==YYLMAX) { fputs("lex: token too long\n",stderr); return 0; }
    \\            yy_ch=input();
    \\            if(yy_ch<0) break;
    \\            yy_ch=(unsigned char)yy_ch;
    \\            yytext[yyleng++]=(char)yy_ch;
    \\            yy_m=0;
    \\            for(yy_i=0;yy_i<yy_n;yy_i++) {
    \\                int pc=yy_a[yy_i];
    \\                const struct yynode *p=&yynodes[pc];
    \\                if(p->bits[yy_ch/8] & (1u << (yy_ch%8))) {
    \\                    yy_b[yy_m]=yy_tag[pc]; yy_a[yy_m++]=p->next;
    \\                }
    \\            }
    \\            yy_n=yy_m;
    \\        }
    \\        if(yyleng==yy_base) { if(yywrap()) return 0; continue; }
    \\        yyless(yy_end);
    \\        switch(yy_best) {
    \\
;
const scanner_end =
    \\        default: ECHO; break;
    \\        }
    \\        continue;
    \\yy_reject:
    \\        /* Re-scan only after REJECT, skipping accepted rules of the
    \\         * same full length before considering shorter matches. */
    \\        yy_limit=yy_full; yy_skipped=yy_best;
    \\        yyless(yy_base); yyprevious=yy_prev;
    \\        goto yy_retry;
    \\    }
    \\}
    \\
;
pub fn run(io: Io, alloc: Allocator, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a };
    var verbose = false;
    var terminal = false;
    var nine = false;
    var input = Io.Writer.Allocating.init(a);
    var files = false;
    for (args) |arg| {
        if (arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |flag| switch (std.ascii.toLower(flag)) {
                't' => terminal = true,
                'v' => verbose = true,
                'n' => verbose = false,
                '9' => nine = true,
                else => return error.Usage,
            };
        } else {
            files = true;
            try input.writer.writeAll(try Io.Dir.cwd().readFileAlloc(io, arg, a, .unlimited));
        }
    }
    if (!files) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        _ = try r.interface.streamRemaining(&input.writer);
    }
    var source = Io.Writer.Allocating.init(a);
    try g.generate(input.written(), &source.writer, nine);
    if (terminal) try out.writeAll(source.written()) else try Io.Dir.cwd().writeFile(io, .{ .sub_path = "lex.yy.c", .data = source.written() });
    if (verbose) std.debug.print("{d} rules, {d} start conditions, {d} NFA states\n", .{ g.rules.items.len, g.states.count(), g.nodes });
    return 0;
}
test "definitions, start conditions, repetitions and multiline actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a };
    var w = Io.Writer.Allocating.init(a);
    try g.generate("%s BODY\nD [0-9]\n%%\n^abc BEGIN BODY;\n<BODY>{D}{2,4} {\nreturn 123;\n}\n[ ]+$ ;\n%%\n", &w.writer, false);
    try std.testing.expectEqual(@as(usize, 3), g.rules.items.len);
    try std.testing.expectEqual(@as(u64, 2), g.rules.items[1].states);
    try std.testing.expect(g.rules.items[2].trailing);
    try std.testing.expect(std.mem.find(u8, w.written(), "return 123;") != null);
}
