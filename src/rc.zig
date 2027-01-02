const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Words = []const Str;
const Alloc = std.mem.Allocator;
const glob = @import("rcglob.zig");
const Env = std.process.Environ.Map;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn is(s: Str, choices: Words) bool {
    for (choices) |word| if (eq(s, word)) return true;
    return false;
}

fn awaitsBody(words: Words) bool {
    if (words.len == 0) return false;
    const last = words[words.len - 1];
    if (is(arrow(last), &.{ "|", "&&", "||" })) return true;
    if (eq(last, "not") and words.len >= 2 and eq(words[words.len - 2], "if")) {
        return words.len == 2 or is(words[words.len - 3], &.{ ";", "{", "(", "&&", "||", "|", "&" });
    }
    if (!eq(last, ")")) return false;
    var i = words.len;
    var depth: usize = 0;
    while (i != 0) {
        i -= 1;
        if (eq(words[i], ")")) depth += 1;
        if (eq(words[i], "(")) {
            depth -= 1;
            if (depth == 0) return i > 0 and is(words[i - 1], &.{ "if", "while", "for", "switch" });
        }
    }
    return false;
}

const RedirectIssue = struct {
    prefix: []Str = &.{},
    offset: usize = 0,
    token: Str = "",
    message: Str = "syntax error",
    followup: ?Str = null,
};

// Scan only the descriptor grammar. Descriptor limits for the child process
// are separate from lexical errors, which can occur even in skipped commands.
fn descriptorEnd(script: Str, first: usize, pipe: bool) usize {
    var i = first;
    while (i < script.len and std.ascii.isDigit(script[i])) i += 1;
    if (i > first and i < script.len and script[i] == '=') {
        i += 1;
        const source = i;
        while (i < script.len and std.ascii.isDigit(script[i])) i += 1;
        if (pipe and source == i) return i;
    }
    if (i > first and i < script.len and script[i] == ']') i += 1;
    return i;
}

// rc/lex.c puts the first byte after '[' into tok before its digit loop,
// so the first digit appears twice in yyerror's token.
fn descriptorToken(a: Alloc, script: Str, start: usize, first: usize, end: usize, newline: bool) !Str {
    const lead = if (first < script.len) script[first .. first + 1] else if (newline) "\n" else "\xff";
    // Both << and <> record the opening byte twice.
    const op = if (script[start] == '<' and first == start + 3) "<<[" else script[start..first];
    return std.mem.concat(a, u8, &.{ op, lead, script[first..end] });
}

const HereDoc = struct {
    line_start: usize,
    tag_index: usize,
    tag: Str,
    quoted: bool,
    body: Str = "",

    fn delimiter(a: Alloc, word: Str) !?Str {
        if (word[0] != '\'') {
            if (std.mem.findAny(u8, word, "'$^`=(") != null) return null;
            // The reference lexer marks glob characters even in a tag.
            var tag = Io.Writer.Allocating.init(a);
            for (word) |ch| {
                if (std.mem.findScalar(u8, "*[?\x01", ch) != null) try tag.writer.writeByte(1);
                try tag.writer.writeByte(ch);
            }
            return tag.written();
        }
        var i: usize = 1;
        while (i < word.len - 1) : (i += 1) {
            if (word[i] != '\'') continue;
            i += 1;
            if (i >= word.len - 1 or word[i] != '\'') return null;
        }
        return try std.mem.replaceOwned(u8, a, word[1 .. word.len - 1], "''", "'");
    }

    // readhere flushes its 4096-byte buffer on the next byte. This
    // boundary also limits delimiter matching and variable names.
    const Chunk = struct { text: Str, newline: bool };
    fn chunk(script: Str, i: *usize) ?Chunk {
        const start = i.*;
        const bytes = script[start..][0..@min(4097, script.len - start)];
        const n = std.mem.findScalar(u8, bytes, '\n') orelse if (bytes.len > 4096) @as(usize, 4096) else return null;
        const newline = bytes[n] == '\n';
        i.* += n + @as(usize, @intFromBool(newline));
        return .{ .text = std.mem.sliceTo(bytes[0..n], 0), .newline = newline };
    }

    fn read(doc: *HereDoc, script: Str, i: *usize, prompting: bool) !void {
        const start = i.*;
        var end = start;
        while (chunk(script, i)) |line| {
            if (eq(line.text, doc.tag)) {
                doc.body = script[start..end];
                return;
            }
            end = i.*;
        }
        if (prompting) return error.UnclosedHere;
        // readhere discards a final unterminated input line.
        doc.body = script[start..end];
        i.* = script.len;
    }
};

fn tokens(a: Alloc, script: Str, newline: bool, issue: *RedirectIssue) ![]Str {
    var docs: std.ArrayList(HereDoc) = .empty;
    return lex(a, script, newline, false, issue, &docs);
}

fn lex(a: Alloc, script: Str, newline: bool, prompting: bool, issue: *RedirectIssue, docs: *std.ArrayList(HereDoc)) ![]Str {
    var next_doc: usize = 0;
    var complete: usize = 0;
    var depth: usize = 0;
    var needs_target = false;
    var list: std.ArrayList(Str) = .empty;
    var i: usize = 0;
    while (i < script.len) {
        const start = i;
        const c = script[i];
        i += 1;
        if (needs_target and std.mem.findScalar(u8, "\n;})&^", c) != null) {
            issue.* = .{ .prefix = list.items[0..complete], .offset = start, .token = switch (c) {
                '\n' => "",
                '&' => if (i < script.len and script[i] == '&') "&&" else "&",
                else => script[start..i],
            } };
            return error.RedirectSyntax;
        }
        switch (c) {
            ' ', '\t', '\r' => continue,
            '#' => {
                while (i < script.len and script[i] != '\n') i += 1;
                continue;
            },
            '\n' => {
                if (awaitsBody(list.items)) continue;
                try list.append(a, ";");
                if (depth == 0) {
                    complete = list.items.len;
                    for (docs.items[next_doc..]) |*doc| try doc.read(script, &i, prompting);
                    next_doc = docs.items.len;
                }
                continue;
            },
            ';', '{', '}', '(', ')', '<' => {},
            '&', '|', '>' => if (i < script.len and script[i] == c) {
                i += 1;
            },
            else => {
                var quoted = false;
                i = start;
                while (i < script.len) : (i += 1) {
                    const k = script[i];
                    if (k == '\'') quoted = !quoted;
                    if (!quoted and std.mem.findScalar(u8, " \t\r\n;{}()<>|&", k) != null) break;
                }
                if (quoted) return error.UnclosedQuote;
            },
        }
        if (c == '(' or c == '{') depth += 1;
        if (c == ')' or c == '}') depth -|= 1;
        const pipe = c == '|' and i == start + 1;
        const redirect = c == '<' or c == '>';
        if (redirect or c == '|') {
            const open = if (c == '<' and i < script.len and (script[i] == '<' or script[i] == '>')) i + 1 else i;
            const spec = (redirect or pipe) and open < script.len and script[open] == '[';
            const first = open + 1;
            const end = if (spec) descriptorEnd(script, first, pipe) else open;
            const malformed = spec and (end == first or script[end - 1] != ']');
            if (malformed or needs_target) {
                issue.* = .{
                    .prefix = list.items[0..complete],
                    .offset = start,
                    .token = if (spec) try descriptorToken(a, script, start, first, end, newline) else script[start..end],
                };
                if (malformed) {
                    issue.message = if (pipe) "pipe syntax" else "redirection syntax";
                    // The reference lexer returns EOF after yyerror. A
                    // partially parsed command then reports a second error.
                    if (depth != 0 or needs_target) {
                        issue.followup = "syntax error";
                    } else if (list.items.len > complete) issue.followup = "missing newline at end of line";
                }
                return error.RedirectSyntax;
            }
            if (c == '<' and open != i and script[i] == '<') i = open;
            if (spec and open == i) {
                i = end;
                if (pipe) _ = try PipeRoute.parse(script[start..i]) else _ = try Redirect.parse(script[start..i]);
            }
        }
        if (needs_target and eq(arrow(list.items[list.items.len - 1]), "<<")) {
            const word = script[start..i];
            const tag = try HereDoc.delimiter(a, word) orelse {
                issue.* = .{ .prefix = list.items[0..complete], .offset = start, .message = "Bad here tag" };
                return error.RedirectSyntax;
            };
            try docs.append(a, .{ .line_start = complete, .tag_index = list.items.len, .tag = tag, .quoted = c == '\'' });
        }
        needs_target = redirect and std.mem.findScalar(u8, script[start..i], '=') == null;
        try list.append(a, script[start..i]);
    }
    if (needs_target) {
        issue.* = .{ .prefix = list.items[0..complete], .offset = script.len, .token = if (newline) "" else "EOF" };
        return error.RedirectSyntax;
    }
    if (next_doc < docs.items.len) {
        issue.* = .{ .prefix = list.items[0..complete], .offset = script.len, .token = "EOF", .message = "missing newline at end of line" };
        return error.RedirectSyntax;
    }
    return list.items;
}

fn closing(words: Words) !usize {
    var depth: usize = 0;
    for (words, 0..) |w, i| {
        if (is(w, &.{ "(", "{" })) depth += 1;
        if (is(w, &.{ ")", "}" })) {
            if (depth == 0) return error.Syntax;
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return error.UnclosedGroup;
}

const Redirect = struct {
    fd: usize,
    source: ?usize = null,
    close: bool = false,

    fn descriptor(digits: Str) !usize {
        if (digits.len == 0) return error.BadRedirect;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.BadRedirect;
        const n = std.fmt.parseInt(usize, digits, 10) catch return error.BadRedirect;
        if (n > 2) return error.BadRedirect;
        return n;
    }

    fn parse(word: Str) !Redirect {
        const open = std.mem.findScalar(u8, word, '[') orelse return .{ .fd = if (word[0] == '<') 0 else 1 };
        const spec = word[open + 1 .. word.len - 1];
        if (std.mem.cutScalar(u8, spec, '=')) |pair| {
            const fd = try descriptor(pair[0]);
            if (pair[1].len == 0) return .{ .fd = fd, .close = true };
            const source = try descriptor(pair[1]);
            if ((fd == 0) != (source == 0)) return error.BadRedirect;
            return .{ .fd = fd, .source = source };
        }
        const fd = try descriptor(spec);
        if ((fd == 0) != (word[0] == '<')) return error.BadRedirect;
        return .{ .fd = fd };
    }
};

const PipeRoute = struct {
    writer: usize = 1,
    reader: usize = 0,
    input: ?Io.File = null,
    output: ?Io.File = null,

    fn parse(word: Str) !PipeRoute {
        if (word.len == 1) return .{};
        const spec = word[2 .. word.len - 1];
        // In rc/lex.c a single number sets fd0. With '=' it is moved
        // into fd1, and the second number becomes fd0 (the left writer).
        if (std.mem.cutScalar(u8, spec, '=')) |pair| return .{
            .writer = try Redirect.descriptor(pair[1]),
            .reader = try Redirect.descriptor(pair[0]),
        };
        return .{ .writer = try Redirect.descriptor(spec) };
    }

    fn open(route: *PipeRoute) !void {
        if (Shell.windows) {
            if (route.reader != 0 or route.writer == 0) return error.BadRedirect;
            const pair = try @import("fileio.zig").p9pipe();
            route.input = pair[0];
            route.output = pair[1];
        } else {
            const pair = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
            route.input = .{ .handle = pair[0], .flags = .{ .nonblocking = false } };
            route.output = .{ .handle = pair[1], .flags = .{ .nonblocking = false } };
        }
    }

    fn close(route: *PipeRoute, io: Io) void {
        if (route.input) |file| file.close(io);
        if (route.output) |file| file.close(io);
    }
};

fn arrow(word: Str) Str {
    if (word.len == 0 or (word[0] != '<' and word[0] != '>' and word[0] != '|')) return word;
    return word[0..(std.mem.findScalar(u8, word, '[') orelse word.len)];
}

fn separator(words: Words, delimiters: Words) !usize {
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        if (is(arrow(words[i]), delimiters)) break;
        if (is(words[i], &.{ "(", "{" })) i += try closing(words[i..]);
    }
    return i;
}

fn concat(a: Alloc, left: Words, right: Words) !Words {
    if (left.len == 0 or right.len == 0) return &.{};
    if (left.len != 1 and right.len != 1 and left.len != right.len) return error.ListLength;
    const result = try a.alloc(Str, @max(left.len, right.len));
    for (result, 0..) |*word, i| word.* = try std.mem.concat(a, u8, &.{ left[i % left.len], right[i % right.len] });
    return result;
}

// The lexer retains slices of the original script. In rc/lex.c only
// adjacent parentheses subscript a variable. A space starts a new list.
fn adjacent(left: Str, right: Str) bool {
    return @intFromPtr(left.ptr) + left.len == @intFromPtr(right.ptr);
}

fn partEnd(words: Words) !usize {
    if (eq(words[0], "(")) return 1 + try closing(words);
    if (words.len < 2) return 1;
    if ((eq(words[0], "`") and eq(words[1], "{")) or
        (eq(words[1], "(") and adjacent(words[0], words[1]) and
            !std.mem.endsWith(u8, words[0], "^") and std.mem.findScalar(u8, words[0], '$') != null))
        return 2 + try closing(words[1..]);
    return 1;
}

fn wordEnd(words: Words) !usize {
    var end = try partEnd(words);
    while (end < words.len) {
        const left = words[end - 1];
        const right = words[end];
        if (!std.mem.endsWith(u8, left, "^") and !std.mem.startsWith(u8, right, "^") and
            !(eq(left, ")") and adjacent(left, right))) break;
        end += try partEnd(words[end..]);
    }
    return end;
}

fn writeSource(out: *Io.Writer, docs: *Io.Writer, words: Words) !void {
    for (words, 0..) |word, i| {
        if (i != 0 and !adjacent(words[i - 1], word)) try out.writeByte(' ');
        if (i != 0 and eq(arrow(words[i - 1]), "<<") and word.len > 0 and word[0] == 0) {
            // Background jobs are re-parsed by rc -c. Quote a fresh tag
            // so the already expanded document is never expanded again.
            const body = word[1..];
            var tag: Str = "_rc_here";
            var buf: [48]u8 = undefined;
            var n: usize = 0;
            while (std.mem.find(u8, body, tag) != null) : (n += 1) tag = try std.fmt.bufPrint(&buf, "_rc_here{d}", .{n});
            try out.print("'{s}'", .{tag});
            try docs.print("{s}{s}\n", .{ body, tag });
        } else try out.writeAll(word);
    }
}

fn subscriptNumber(text: *Str) usize {
    var n: usize = 0;
    while (text.len != 0 and std.ascii.isDigit(text.*[0])) {
        n = n *| 10 +| (text.*[0] - '0');
        text.* = text.*[1..];
    }
    return n;
}

// rc/exec.c subwords consumes decimal prefixes and uses one-based,
// inclusive ranges. Out-of-bounds starts and reversed spans contribute no words.
fn subwords(values: Words, index: Str) Words {
    var rest = index;
    const first = subscriptNumber(&rest);
    if (first == 0 or first > values.len) return &.{};
    var last = first;
    if (rest.len != 0 and rest[0] == '-') {
        rest = rest[1..];
        last = if (rest.len == 0) values.len else @min(values.len, subscriptNumber(&rest));
    }
    if (last < first) return &.{};
    return values[first - 1 .. last];
}

const Shell = struct {
    const Streams = [3]std.process.SpawnOptions.StdIo;
    io: Io,
    a: Alloc,
    env: Env,
    out: *Io.Writer,
    vars: std.StringHashMapUnmanaged(Words) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    functions: std.StringHashMapUnmanaged(Words) = .empty,
    status: u8 = 0,
    status_words: ?Words = null,
    flags: [256]bool = @splat(false),
    exiting: bool = false,
    command_error: bool = false,
    check_errors: bool = false,
    last_if: bool = false,
    streams: Streams = @splat(.inherit),
    capture: ?*Io.Writer = null,
    cwd: Str,
    bin: ?Str,
    depth: usize = 0,
    custom_path: bool = false,

    // rc/var.c converts the list and scalar in both directions. An empty
    // component in a nonempty PATH denotes the shell's current directory.
    fn setPath(sh: *Shell, scalar: Str) !void {
        var dirs: std.ArrayList(Str) = .empty;
        if (scalar.len != 0) {
            var parts = std.mem.splitScalar(u8, scalar, std.fs.path.delimiter);
            while (parts.next()) |dir| try dirs.append(sh.a, if (dir.len == 0) "." else dir);
        }
        try sh.vars.put(sh.a, "path", dirs.items);
        try sh.vars.put(sh.a, "PATH", try sh.one(scalar));
        sh.custom_path = true;
    }

    fn searchPath(sh: *Shell, name: Str) !Words {
        const dirs = try sh.get("path");
        if (dirs.len == 0 or std.fs.path.isAbsolute(name) or
            std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../") or
            (@import("builtin").os.tag == .windows and
                (std.mem.startsWith(u8, name, ".\\") or std.mem.startsWith(u8, name, "..\\")))) return &.{""};
        return dirs;
    }

    fn one(sh: *Shell, s: Str) !Words {
        const v = try sh.a.alloc(Str, 1);
        v[0] = s;
        return v;
    }

    // rc/exec.c truestatus examines only the first word. Numeric conversion
    // happens on exit, so a nonzero number that wraps to zero still fails &&.
    fn assignStatus(sh: *Shell, value: Words) void {
        sh.status_words = value;
        sh.status = @intFromBool(value.len != 0 and std.mem.trim(u8, value[0], "0|").len != 0);
    }

    fn exitCode(sh: *Shell) u8 {
        const words = sh.status_words orelse return sh.status;
        if (sh.status == 0 or words.len == 0) return 0;
        const n = @import("strtol.zig").atoi(words[0]);
        return if (n == 0) 1 else @truncate(@as(u32, @bitCast(n)));
    }

    fn get(sh: *Shell, name: Str) !Words {
        if (eq(name, "status")) return sh.status_words orelse sh.one(if (sh.status == 0) "" else try std.fmt.allocPrint(sh.a, "{d}", .{sh.status}));
        if (std.fmt.parseInt(usize, name, 10)) |i| {
            if (i > 0) {
                const args = sh.vars.get("*") orelse return &.{};
                return if (i > args.len) &.{} else args[i - 1 .. i];
            }
        } else |_| {}
        if (sh.vars.get(name)) |v| return v;
        if (Env.validateKeyForFetch(name)) if (sh.env.get(name)) |v| {
            var list: std.ArrayList(Str) = .empty;
            var parts = std.mem.splitScalar(u8, try sh.a.dupe(u8, v), 1);
            while (parts.next()) |part| try list.append(sh.a, part);
            return list.items;
        };
        return &.{};
    }

    fn expand(sh: *Shell, s: Str) !Words {
        var result: Words = &.{""};
        var i: usize = 0;
        while (i < s.len) {
            const start = i;
            switch (s[i]) {
                '^' => {
                    i += 1;
                    continue;
                },
                '\'' => {
                    i += 1;
                    var literal: std.ArrayList(u8) = .empty;
                    while (i < s.len) {
                        const c = s[i];
                        i += 1;
                        if (c == '\'') {
                            if (i == s.len or s[i] != '\'') break;
                            i += 1;
                        }
                        try literal.append(sh.a, c);
                    }
                    result = try concat(sh.a, result, &.{literal.items});
                },
                '$' => {
                    i += 1;
                    const mod = if (i < s.len) s[i] else 0;
                    if (mod == '#' or mod == '"') i += 1;
                    const first = i;
                    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '*')) i += 1;
                    const values = try sh.get(s[first..i]);
                    const v = if (mod == '#') try sh.one(try std.fmt.allocPrint(sh.a, "{d}", .{values.len})) else if (mod == '"') try sh.one(try std.mem.join(sh.a, " ", values)) else values;
                    result = try concat(sh.a, result, v);
                },
                else => {
                    while (i < s.len and std.mem.findScalar(u8, "^'$", s[i]) == null) i += 1;
                    result = try concat(sh.a, result, &.{s[start..i]});
                },
            }
        }
        return result;
    }

    fn substitute(sh: *Shell, body: Words) anyerror!Words {
        var result = Io.Writer.Allocating.init(sh.a);
        var child = sh.*;
        child.out = &result.writer;
        child.capture = child.out;
        child.streams[1] = .pipe;
        child.jobs = .empty;
        defer for (child.jobs.items) |job| job.detach();
        child.vars = try sh.vars.clone(sh.a);
        child.functions = try sh.functions.clone(sh.a);
        child.env = Env.init(sh.a);
        try child.env.putAll(&sh.env);
        try child.eval(body);
        // The parent waits for the substitution and observes its exit
        // code, not the child's internal diagnostic string.
        sh.status = child.exitCode();
        sh.status_words = null;
        const ifs: Words = sh.vars.get("ifs") orelse &.{" \t\n"};
        const delimiters = try std.mem.join(sh.a, "", ifs);
        var fields = std.mem.tokenizeAny(u8, result.written(), delimiters);
        var items: std.ArrayList(Str) = .empty;
        while (fields.next()) |field| try items.append(sh.a, field);
        return items.items;
    }

    fn expandAll(sh: *Shell, words: Words) anyerror!Words {
        return sh.expandWords(words, false);
    }

    fn expandPart(sh: *Shell, part: Words) anyerror!Words {
        const w = part[0];
        if (eq(w, "(")) return sh.expandWords(part[1 .. part.len - 1], true);
        if (part.len == 1) return sh.expand(try glob.mark(sh.a, w));
        if (eq(w, "`")) return sh.substitute(part[2 .. part.len - 1]);

        // Select before concatenating, even when the prefix is itself a list.
        const dollar = std.mem.findScalarLast(u8, w, '$').?;
        const values = try sh.expand(try glob.mark(sh.a, w[dollar..]));
        var selected: std.ArrayList(Str) = .empty;
        for (try sh.expandWords(part[2 .. part.len - 1], true)) |index|
            try selected.appendSlice(sh.a, subwords(values, index));
        if (dollar == 0) return selected.items;
        return concat(sh.a, try sh.expand(try glob.mark(sh.a, w[0..dollar])), selected.items);
    }

    fn expandWords(sh: *Shell, words: Words, matching: bool) anyerror!Words {
        var list: std.ArrayList(Str) = .empty;
        var rest = words;
        while (rest.len != 0) {
            const end = try wordEnd(rest);
            var word = rest[0..end];
            rest = rest[end..];
            var value: ?Words = null;
            while (word.len != 0) {
                const n = try partEnd(word);
                const part = try sh.expandPart(word[0..n]);
                value = if (value) |left| try concat(sh.a, left, part) else part;
                word = word[n..];
            }
            if (matching) try list.appendSlice(sh.a, value.?) else for (value.?) |pat| try glob.expand(sh.a, sh.io, sh.cwd, pat, &list);
        }
        return list.items;
    }

    fn hereBody(sh: *Shell, doc: HereDoc) !Str {
        // Keep arbitrary document contents opaque to word and operator
        // parsing. The pipeline consumes this marker and the raw bytes.
        var out = Io.Writer.Allocating.init(sh.a);
        try out.writer.writeByte(0);
        var pos: usize = 0;
        while (HereDoc.chunk(doc.body, &pos)) |chunk| {
            if (doc.quoted) try out.writer.writeAll(chunk.text) else try sh.hereSubst(&out.writer, chunk.text);
            if (chunk.newline) try out.writer.writeByte('\n');
        }
        if (pos < doc.body.len) {
            // A delimiter in the next chunk may end a line mid-buffer.
            const tail = std.mem.sliceTo(doc.body[pos..], 0);
            if (doc.quoted) try out.writer.writeAll(tail) else try sh.hereSubst(&out.writer, tail);
        }
        return out.written();
    }

    fn hereSubst(sh: *Shell, out: *Io.Writer, text: Str) !void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            i += 1;
            if (c != '$') {
                // here.c copies a lead byte and its following bytes
                // together, even if one of those bytes is a dollar.
                const extra: usize = switch (c) {
                    0xa0...0xf5 => 1,
                    0xf6...0xf7 => 2,
                    else => 0,
                };
                const end = @min(i + extra, text.len);
                try out.writeAll(text[i - 1 .. end]);
                i = end;
                continue;
            }
            if (i < text.len and text[i] == '$') {
                try out.writeByte('$');
                i += 1;
                continue;
            }
            const start = i;
            while (i < text.len and text[i] > ' ' and std.mem.findScalar(u8, "!\"#$%&'()+,-./:;<=>?@[\\]^`{|}~", text[i]) == null) i += 1;
            if (i != start) {
                for (try sh.get(text[start..i]), 0..) |word, n| {
                    if (n != 0) try out.writeByte(' ');
                    try out.writeAll(word);
                }
            }
            if (i < text.len and text[i] == '^') i += 1;
        }
    }

    fn prepareHere(sh: *Shell, words: []Str, docs: []const HereDoc) anyerror!Words {
        // rc substitutes when it compiles a line. Earlier lines have run,
        // but assignments before a semicolon on this line have not.
        var start: usize = 0;
        for (docs) |doc| {
            if (doc.tag_index >= words.len) break;
            if (doc.line_start > start) {
                try sh.eval(words[start..doc.line_start]);
                if (sh.exiting) return &.{};
                start = doc.line_start;
            }
            words[doc.tag_index] = try sh.hereBody(doc);
        }
        return words[start..];
    }

    fn parseScript(sh: *Shell, source: Str, name: ?Str, prompt: bool, newline: bool) anyerror!?Words {
        var issue: RedirectIssue = .{};
        var docs: std.ArrayList(HereDoc) = .empty;
        const script = if (newline and std.mem.find(u8, source, "<<") != null) try std.mem.concat(sh.a, u8, &.{ source, "\n" }) else source;
        const words = lex(sh.a, script, newline, prompt and newline, &issue, &docs) catch |err| {
            if (err != error.RedirectSyntax) return err;
            // rc compiles one complete line at a time. Never run a partial
            // line, even the commands before a semicolon on that line.
            try sh.eval(try sh.prepareHere(issue.prefix, docs.items));
            if (sh.exiting) return null;
            try sh.out.flush();
            const line = 2 + std.mem.countScalar(u8, script[0..issue.offset], '\n');
            var msg = Io.Writer.Allocating.init(sh.a);
            try msg.writer.writeAll("rc: ");
            if (name) |file| {
                try msg.writer.print("{s}:", .{file});
                if (!prompt) try msg.writer.print("{d}:", .{line});
                try msg.writer.writeByte(' ');
            } else try msg.writer.print("line {d}: ", .{line});
            if (issue.token.len != 0) {
                try msg.writer.writeAll("token ");
                try @import("flags.zig").quote(&msg.writer, issue.token);
                try msg.writer.writeAll(": ");
            }
            std.debug.print("{s}{s}\n", .{ msg.written(), issue.message });
            if (issue.followup) |next| std.debug.print("{s}{s}\n", .{ msg.written(), next });
            sh.assignStatus(try sh.one(issue.followup orelse issue.message));
            return null;
        };
        return try sh.prepareHere(words, docs.items);
    }

    fn evalScript(sh: *Shell, script: Str, name: ?Str) anyerror!void {
        if (try sh.parseScript(script, name, false, name == null)) |words| try sh.eval(words);
    }

    fn eval(sh: *Shell, words: Words) anyerror!void {
        if (sh.depth >= 128) return error.RecursionLimit;
        sh.depth += 1;
        defer sh.depth -= 1;
        var rest = words;
        while (rest.len != 0 and !sh.exiting) {
            const end = try separator(rest, &.{ ";", "&" });
            if (end < rest.len and eq(rest[end], "&")) {
                if (end == 0) return error.Syntax;
                try sh.background(rest[0..end]);
            } else if (end != 0) try sh.chain(rest[0..end]);
            rest = rest[@min(end + 1, rest.len)..];
        }
    }

    fn chain(sh: *Shell, words: Words) anyerror!void {
        var rest = words;
        var run_it = true;
        while (rest.len != 0 and !sh.exiting) {
            const end = try separator(rest, &.{ "&&", "||" });
            if (run_it) {
                const saved = sh.check_errors;
                defer sh.check_errors = saved;
                if (end != rest.len) sh.check_errors = false;
                try sh.command(rest[0..end]);
            }
            if (end == rest.len) break;
            run_it = (sh.status == 0) == eq(rest[end], "&&");
            rest = rest[end + 1 ..];
        }
    }

    fn runSwitch(sh: *Shell, cond: Words, body: Words) anyerror!void {
        if (body.len < 2 or !eq(body[0], "{") or try closing(body) != body.len - 1) return error.Syntax;
        const value = try std.mem.join(sh.a, " ", try sh.expandAll(cond));
        // Only a case at the start of a top-level statement ends an arm.
        var statements = body[1 .. body.len - 1];
        var matched = false;
        var arm: ?Words = null;
        while (statements.len != 0) {
            const end = try separator(statements, &.{";"});
            const stmt = statements[0..end];
            const next = statements[@min(end + 1, statements.len)..];
            if (stmt.len != 0 and eq(stmt[0], "case")) {
                if (matched) break;
                arm = next;
                for (stmt[1..]) |word| {
                    for (try sh.expand(try glob.mark(sh.a, word))) |pattern| {
                        if (glob.matches(pattern, value)) {
                            matched = true;
                            break;
                        }
                    }
                    if (matched) break;
                }
            } else if (stmt.len != 0 and arm == null) return error.Syntax;
            statements = next;
        }
        if (matched) try sh.eval(arm.?[0 .. arm.?.len - statements.len]);
    }

    fn writeWord(sh: *Shell, word: Str) !void {
        // rc's %q accepts glob characters and quotes only lexical separators.
        if (word.len == 0 or std.mem.findAny(u8, word, "\n \t#;&|^$=`'{}()<>") != null)
            return @import("flags.zig").quote(sh.out, word);
        try sh.out.writeAll(word);
    }

    fn commandError(sh: *Shell, message: Str) void {
        std.debug.print("rc: {s}\n", .{message});
        sh.status = 1;
        sh.status_words = &.{"error"};
        // Xerror1 unwinds to the next interactive prompt.
        sh.exiting = true;
        sh.command_error = true;
    }

    fn whatis(sh: *Shell, names: Words) !void {
        if (names.len == 0) return sh.commandError("Usage: whatis name ...");
        sh.status = 0;
        for (names) |name| {
            const values = try sh.get(name);
            if (values.len != 0) {
                try sh.out.print("{s}=", .{name});
                if (values.len > 1) try sh.out.writeByte('(');
                for (values, 0..) |value, i| {
                    if (i != 0) try sh.out.writeByte(' ');
                    try sh.writeWord(value);
                }
                if (values.len > 1) try sh.out.writeByte(')');
                try sh.out.writeByte('\n');
            }
            if (sh.functions.get(name)) |body| {
                try sh.out.print("fn {s} {{", .{name});
                var prev: Str = "";
                for (body) |word| {
                    if (eq(word, ";") and is(prev, &.{ "", ";" })) continue;
                    if (!is(prev, &.{ "", ";", "{", "(", ")" }) and !is(word, &.{ ";", "}", "(", ")" }))
                        try sh.out.writeByte(' ');
                    try sh.out.writeAll(word);
                    prev = word;
                }
                try sh.out.writeAll("}\n");
                continue;
            }
            if (is(name, &.{ "cd", "whatis", "wait", "eval", "exec", "exit", "shift", ".", "flag" })) {
                try sh.out.print("builtin {s}\n", .{name});
                continue;
            }
            const executable = try sh.programName(name);
            const dirs = try sh.searchPath(name);
            for (dirs) |dir| {
                const candidate = if (dir.len == 0) executable else try std.mem.concat(sh.a, u8, &.{ dir, "/", executable });
                const full = try std.fs.path.resolve(sh.a, &.{ sh.cwd, candidate });
                Io.Dir.cwd().access(sh.io, full, .{ .execute = true }) catch continue;
                const info = Io.Dir.cwd().statFile(sh.io, full, .{}) catch continue;
                if (info.kind == .directory) continue;
                try sh.out.print("{s}\n", .{candidate});
                break;
            } else if (values.len == 0) {
                try sh.out.flush();
                std.debug.print("{s}: not found\n", .{name});
                sh.status = 1;
                sh.status_words = &.{"not found"};
            }
        }
    }

    fn programName(sh: *Shell, name: Str) !Str {
        const ext = @import("builtin").target.exeFileExt();
        if (ext.len == 0 or std.ascii.endsWithIgnoreCase(name, ext)) return name;
        return std.mem.concat(sh.a, u8, &.{ name, ext });
    }

    fn changeDirectory(sh: *Shell, args: Words) !void {
        sh.status = 1;
        sh.status_words = &.{"can't cd"};
        if (args.len > 1) {
            std.debug.print("Usage: cd [directory]\n", .{});
            return;
        }
        const name = if (args.len == 1) args[0] else blk: {
            const home = try sh.get("home");
            if (home.len == 0) {
                std.debug.print("Can't cd -- $home empty\n", .{});
                return;
            }
            break :blk home[0];
        };
        const search = try sh.get("cdpath");
        const dirs: Words = if (args.len == 0 or search.len == 0 or std.fs.path.isAbsolute(name)) &.{""} else search;
        var last: anyerror = error.FileNotFound;
        for (dirs) |dir| {
            const candidate = if (dir.len == 0) name else try std.mem.concat(sh.a, u8, &.{ dir, "/", name });
            const full = try std.fs.path.resolve(sh.a, &.{ sh.cwd, candidate });
            var dest = Io.Dir.cwd().openDir(sh.io, full, .{}) catch |err| {
                last = err;
                continue;
            };
            dest.close(sh.io);
            sh.cwd = full;
            try sh.env.put("PWD", full);
            if (dir.len > 0 and !eq(dir, ".")) std.debug.print("{s}\n", .{candidate});
            sh.status = 0;
            sh.status_words = null;
            return;
        }
        std.debug.print("Can't cd {s}: {s}\n", .{ name, @import("metadata.zig").errorText(last) });
    }

    fn command(sh: *Shell, words: Words) anyerror!void {
        if (words.len == 0) return;
        const cmd = words[0];
        if (eq(cmd, "!")) {
            try sh.command(words[1..]);
            if (!sh.exiting) {
                sh.status = @intFromBool(sh.status == 0);
                sh.status_words = if (sh.status == 0) null else &.{"false"};
            }
            return;
        }
        if (eq(cmd, "{")) {
            const end = try closing(words);
            if (end + 1 == words.len) return sh.eval(words[1..end]);
            if (!is(arrow(words[end + 1]), &.{ "<", "<<", ">", ">>" }) or
                try separator(words, &.{"|"}) != words.len) return error.Syntax;
            return sh.pipeline(words, null, false);
        }
        if (eq(cmd, "fn") and words.len == 2) {
            _ = sh.functions.remove(words[1]);
            return;
        }
        if (eq(cmd, "fn") and words.len >= 4 and eq(words[2], "{")) {
            const end = 2 + try closing(words[2..]);
            try sh.functions.put(sh.a, words[1], words[3..end]);
            return;
        }
        if (eq(cmd, "if") and words.len > 1 and eq(words[1], "not")) {
            if (!sh.last_if) try sh.eval(words[2..]);
            return;
        }
        if (words.len > 1 and eq(words[1], "(") and is(cmd, &.{ "if", "for", "while", "switch" })) {
            const end = 1 + try closing(words[1..]);
            const body = words[end + 1 ..];
            const cond = words[2..end];
            if (eq(cmd, "switch")) return sh.runSwitch(cond, body);
            if (eq(cmd, "for")) {
                if (cond.len == 0) return error.Syntax;
                const items = if (cond.len == 1) try sh.get("*") else if (eq(cond[1], "in")) try sh.expandAll(cond[2..]) else return error.Syntax;
                const old = try sh.get(cond[0]);
                for (items) |item| {
                    try sh.vars.put(sh.a, cond[0], try sh.one(item));
                    try sh.eval(body);
                    if (sh.exiting) break;
                }
                try sh.vars.put(sh.a, cond[0], old);
                return;
            }
            while (!sh.exiting) {
                {
                    const saved = sh.check_errors;
                    defer sh.check_errors = saved;
                    sh.check_errors = false;
                    try sh.eval(cond);
                }
                const yes = sh.status == 0;
                if (yes) try sh.eval(body);
                if (eq(cmd, "if")) {
                    sh.last_if = yes;
                    break;
                }
                if (!yes) break;
            }
            return;
        }
        if (if (arrow(cmd).len == cmd.len) std.mem.cutScalar(u8, cmd, '=') else null) |pair| {
            if (pair[0].len == 0) return error.Syntax;
            var n: usize = 1;
            const value = if (eq(pair[1], "`") and words.len > 1 and eq(words[1], "{")) blk: {
                n = 2 + try closing(words[1..]);
                break :blk try sh.substitute(words[2 .. n - 1]);
            } else if (std.mem.findScalar(u8, pair[1], '$') != null and words.len > 1 and eq(words[1], "(") and adjacent(cmd, words[1])) blk: {
                n = try wordEnd(words);
                const rhs = try sh.a.dupe(Str, words[0..n]);
                rhs[0] = pair[1];
                break :blk try sh.expandAll(rhs);
            } else if (pair[1].len == 0 and words.len > 1 and eq(words[1], "(")) blk: {
                n = 2 + try closing(words[1..]);
                break :blk try sh.expandAll(words[2 .. n - 1]);
            } else try sh.expandAll(&.{pair[1]});
            if (eq(pair[0], "status")) {
                const saved = sh.status;
                const saved_words = sh.status_words;
                sh.assignStatus(value);
                if (n < words.len) {
                    defer if (!sh.exiting) {
                        sh.status = saved;
                        sh.status_words = saved_words;
                    };
                    try sh.eval(words[n..]);
                }
                return;
            }
            if (is(pair[0], &.{ "path", "PATH" })) {
                const old = try sh.get("path");
                const old_scalar = try sh.get("PATH");
                const custom = sh.custom_path;
                try sh.setPath(if (eq(pair[0], "path")) try std.mem.join(sh.a, &.{std.fs.path.delimiter}, value) else if (value.len == 0) "" else value[0]);
                if (n < words.len) {
                    defer {
                        sh.vars.getPtr("path").?.* = old;
                        sh.vars.getPtr("PATH").?.* = old_scalar;
                        sh.custom_path = custom;
                    }
                    try sh.eval(words[n..]);
                }
                return;
            }
            const old = try sh.get(pair[0]);
            try sh.vars.put(sh.a, pair[0], value);
            if (n < words.len) {
                try sh.eval(words[n..]);
                try sh.vars.put(sh.a, pair[0], old);
            }
            return;
        }
        if (try separator(words, &.{ "|", "<", "<<", ">", ">>" }) != words.len) return sh.pipeline(words, null, false);
        // rc checks simple commands before negation, leaving conditional
        // tests and the left sides of && and || free to fail.
        defer if (sh.check_errors and sh.status != 0) {
            sh.exiting = true;
        };
        // Xmatch expands the patterns first, then joins the entire subject
        // list with spaces. Neither side goes through filesystem globbing.
        if (eq(cmd, "~") and words.len > 1) {
            const end = 1 + try wordEnd(words[1..]);
            const patterns = try sh.expandWords(words[end..], true);
            const subject = try std.mem.join(sh.a, " ", try sh.expandWords(words[1..end], true));
            for (patterns) |pattern| {
                if (glob.matches(pattern, subject)) return sh.assignStatus(&.{""});
            }
            return sh.assignStatus(&.{"no match"});
        }
        var args = try sh.expandAll(words);
        if (args.len == 0) return sh.commandError("empty argument list");
        if (sh.functions.get(args[0])) |body| {
            const old = try sh.get("*");
            try sh.vars.put(sh.a, "*", args[1..]);
            try sh.eval(body);
            try sh.vars.put(sh.a, "*", old);
            return;
        }
        const previous = sh.status_words;
        sh.status_words = null;
        if (eq(args[0], "builtin")) {
            if (args.len == 1) {
                std.debug.print("builtin: empty argument list\n", .{});
                sh.status = 1;
                sh.status_words = &.{"empty arg list"};
                return;
            }
            args = args[1..];
        }
        if (eq(args[0], "flag")) {
            if (args.len == 2) {
                const index = if (args[1].len == 0) 0 else args[1][0];
                sh.status = @intFromBool(!sh.flags[index]);
                if (sh.status != 0) sh.status_words = &.{"flag not set"};
            } else if (args.len == 3 and args[1].len == 1 and is(args[2], &.{ "+", "-" })) {
                sh.flags[args[1][0]] = eq(args[2], "+");
                // execflag changes the flag without setting status.
                sh.status_words = previous;
            } else sh.commandError("Usage: flag [letter] [+-]");
        } else if (eq(args[0], "shift")) {
            if (args.len > 2) {
                std.debug.print("Usage: shift [n]\n", .{});
                sh.status = 1;
                sh.status_words = &.{"shift usage"};
                return;
            }
            const old = try sh.get("*");
            const count = if (args.len == 2) @import("strtol.zig").atoi(args[1]) else 1;
            // C decrements until the count is zero or the list is empty.
            const n = if (count < 0) old.len else @min(old.len, @as(usize, @intCast(count)));
            try sh.vars.put(sh.a, "*", old[n..]);
            sh.status = 0;
        } else if (eq(args[0], "wait")) {
            try sh.waitJobs(args[1..]);
        } else if (eq(args[0], "whatis")) {
            try sh.whatis(args[1..]);
        } else if (eq(args[0], "cd")) {
            try sh.changeDirectory(args[1..]);
        } else if (eq(args[0], "exit")) {
            sh.exiting = true;
            if (args.len > 2) std.debug.print("Usage: exit [status]\nExiting anyway\n", .{});
            if (args.len > 1) sh.assignStatus(args[1..2]) else sh.status_words = previous;
        } else if (eq(args[0], "eval")) {
            if (args.len == 1) return sh.commandError("Usage: eval cmd ...");
            sh.status_words = previous;
            try sh.evalScript(try std.mem.join(sh.a, " ", args[1..]), null);
        } else if (eq(args[0], ".") and args.len >= 2) {
            try sh.sourceFile(args[1], args[2..]);
        } else if (eq(args[0], "exec")) {
            sh.status_words = previous;
            try sh.pipeline(words, args[1..], true);
        } else {
            sh.status_words = previous;
            try sh.pipeline(words, args, false);
        }
    }

    fn sourceFile(sh: *Shell, name: Str, params: Words) anyerror!void {
        const old = try sh.get("*");
        const zero = try sh.get("0");
        try sh.vars.put(sh.a, "*", params);
        try sh.vars.put(sh.a, "0", try sh.one(name));
        defer {
            sh.vars.getPtr("*").?.* = old;
            sh.vars.getPtr("0").?.* = zero;
        }
        const root = (try sh.get("PLAN9"));
        const plan = if (root.len != 0) root[0] else if (sh.bin) |dir| std.fs.path.dirname(dir) orelse "." else ".";
        const planbin = try std.fs.path.join(sh.a, &.{ plan, "bin" });
        const basename = std.fs.path.basename(name);
        const dirs = try sh.searchPath(name);
        for (dirs) |dir| {
            const path = try std.fs.path.resolve(sh.a, &.{ sh.cwd, dir, name });
            // Only the installed scripts are compiled aliases. A script
            // of the same name earlier in path is ordinary rc source.
            const parent = std.fs.path.dirname(path) orelse "";
            if (is(basename, &.{ "9.rc", "u.rc" }) and
                (eq(parent, sh.bin orelse "") or eq(parent, try std.fs.path.resolve(sh.a, &.{ sh.cwd, planbin }))))
            {
                const unix = eq(basename, "u.rc");
                if (!unix and root.len == 0) try sh.vars.put(sh.a, "PLAN9", try sh.one(plan));
                if (!unix or root.len == 1) {
                    const before = try sh.get("path");
                    var updated: std.ArrayList(Str) = .empty;
                    if (!unix and (before.len == 0 or !eq(before[0], planbin))) try updated.append(sh.a, planbin);
                    for (before) |part| if (!unix or !eq(part, planbin)) try updated.append(sh.a, part);
                    if (unix) try updated.append(sh.a, planbin);
                    try sh.setPath(try std.mem.join(sh.a, &.{std.fs.path.delimiter}, updated.items));
                }
                sh.status = 0;
                if (params.len != 0) {
                    try sh.pipeline(&.{"exec"}, params, true);
                }
                return;
            }
            const body = Io.Dir.cwd().readFileAlloc(sh.io, path, sh.a, .unlimited) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            return sh.evalScript(body, name);
        }
        return error.FileNotFound;
    }

    // On Windows a .file redirection reopens its handle. An anonymous
    // pipe already connected to another child cannot be reopened that way.
    fn relay(io: Io, from: Io.File, to: Io.File) Io.Cancelable!void {
        defer from.close(io);
        defer to.close(io);
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = from.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            if (n == 0) return;
            to.writeStreamingAll(io, buf[0..n]) catch return;
        }
    }

    fn forwardOutput(sh: *Shell, relays: *Io.Group, source: *?Io.File, file: Io.File) !void {
        const copy = try @import("fileio.zig").p9dup(file, null);
        errdefer copy.close(sh.io);
        try relays.concurrent(sh.io, relay, .{ sh.io, source.*.?, copy });
        source.* = null;
    }

    fn spawn(sh: *Shell, argv: []Str, options: std.process.SpawnOptions) !std.process.Child {
        const program = argv[0];
        defer argv[0] = program;
        const ext = @import("builtin").target.exeFileExt();
        if (!sh.custom_path) {
            if (sh.bin) |bin| {
                if (std.meta.stringToEnum(@import("command.zig").Command, program) != null) {
                    const name = try std.mem.concat(sh.a, u8, &.{ program, ext });
                    argv[0] = try std.fs.path.join(sh.a, &.{ bin, name });
                    // Manifest-only builds have 9 but no sibling echo.
                    // Keep echo in a child so its writes, diagnostics and
                    // status are identical with and without redirections.
                    if (eq(program, "echo")) {
                        return std.process.spawn(sh.io, options) catch |err| {
                            if (err != error.FileNotFound) return err;
                            const args = try sh.a.alloc(Str, argv.len + 1);
                            args[0] = try std.fs.path.join(sh.a, &.{ bin, if (windows) "9.exe" else "9" });
                            args[1] = program;
                            @memcpy(args[2..], argv[1..]);
                            var fallback = options;
                            fallback.argv = args;
                            return std.process.spawn(sh.io, fallback);
                        };
                    }
                }
            }
            return std.process.spawn(sh.io, options);
        }
        // spawn would search the parent process PATH. Resolve each candidate
        // in rc's own cwd and let the OS decide whether it is executable.
        const executable = try sh.programName(program);
        var denied = false;
        for (try sh.searchPath(program)) |dir| {
            argv[0] = try std.fs.path.resolve(sh.a, &.{ sh.cwd, dir, executable });
            return std.process.spawn(sh.io, options) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                error.AccessDenied => {
                    denied = true;
                    continue;
                },
                else => return err,
            };
        }
        return if (denied) error.AccessDenied else error.FileNotFound;
    }

    const windows = @import("builtin").os.tag == .windows;
    const Job = struct {
        child: std.process.Child,
        pid: u32,
        status: ?u8 = null,

        extern "kernel32" fn GetProcessId(std.os.windows.HANDLE) callconv(.winapi) u32;
        extern "kernel32" fn WaitForSingleObject(std.os.windows.HANDLE, u32) callconv(.winapi) u32;
        extern "kernel32" fn CloseHandle(std.os.windows.HANDLE) callconv(.winapi) i32;

        fn detach(job: Job) void {
            if (windows and job.status == null) {
                _ = CloseHandle(job.child.thread_handle);
                _ = CloseHandle(job.child.id.?);
            }
        }
        fn wait(job: *Job, io: Io) !u8 {
            if (job.status) |status| return status;
            return switch (try job.child.wait(io)) {
                .exited => |n| n,
                else => 1,
            };
        }
    };

    // Reap finished processes without losing the result of a later wait $apid.
    fn reap(sh: *Shell) void {
        for (sh.jobs.items) |*job| {
            if (job.status != null) continue;
            if (windows) {
                if (Job.WaitForSingleObject(job.child.id.?, 0) == 0)
                    job.status = job.wait(sh.io) catch 1;
            } else {
                var status: i32 = 0;
                if (std.posix.system.waitpid(job.child.id.?, &status, std.posix.W.NOHANG) == job.child.id.?) {
                    const bits: u32 = @bitCast(status);
                    job.status = if (std.posix.W.IFEXITED(bits)) std.posix.W.EXITSTATUS(bits) else 1;
                }
            }
        }
    }
    fn waitJobs(sh: *Shell, args: Words) !void {
        if (args.len > 1) return error.Usage;
        const pid = if (args.len == 1) try std.fmt.parseInt(u32, args[0], 10) else null;
        var i: usize = 0;
        while (i < sh.jobs.items.len) {
            const job = &sh.jobs.items[i];
            if (pid != null and pid.? != job.pid) {
                i += 1;
                continue;
            }
            sh.status = try job.wait(sh.io);
            _ = sh.jobs.orderedRemove(i);
            if (pid != null) break;
        }
    }
    fn environment(sh: *Shell) !Env {
        var child_env = Env.init(sh.a);
        try child_env.putAll(&sh.env);
        const status = try sh.get("status");
        if (status.len == 0) {
            _ = child_env.swapRemove("status");
        } else try child_env.put("status", try std.mem.join(sh.a, "\x01", status));
        var it = sh.vars.iterator();
        while (it.next()) |entry| {
            if (Env.validateKeyForPut(entry.key_ptr.*)) try child_env.put(entry.key_ptr.*, try std.mem.join(sh.a, "\x01", entry.value_ptr.*));
        }
        if (sh.vars.get("PATH")) |paths| try child_env.put("PATH", paths[0]);
        return child_env;
    }

    // Like rc's non-fork Xasync, run the entire chain in a separate rc
    // with null input. Leave stdout and stderr connected to the terminal.
    fn background(sh: *Shell, words: Words) !void {
        try sh.out.flush();
        sh.reap();
        const bin = sh.bin orelse return error.FileNotFound;
        const rc = try std.fs.path.join(sh.a, &.{ bin, if (windows) "rc.exe" else "rc" });
        var source = Io.Writer.Allocating.init(sh.a);
        if (sh.custom_path) try source.writer.writeAll("PATH=$PATH;");
        var docs = Io.Writer.Allocating.init(sh.a);
        var funcs = sh.functions.iterator();
        while (funcs.next()) |f| {
            try source.writer.print("fn {s} {{ ", .{f.key_ptr.*});
            try writeSource(&source.writer, &docs.writer, f.value_ptr.*);
            try source.writer.writeAll(" };");
        }
        try writeSource(&source.writer, &docs.writer, words);
        if (docs.written().len != 0) {
            try source.writer.writeByte('\n');
            try source.writer.writeAll(docs.written());
        }
        var args: std.ArrayList(Str) = .empty;
        try args.appendSlice(sh.a, &.{ rc, "-c", source.written() });
        try args.appendSlice(sh.a, try sh.get("*"));
        const env = try sh.environment();
        try sh.jobs.ensureUnusedCapacity(sh.a, 1);
        const child = try std.process.spawn(sh.io, .{ .argv = args.items, .cwd = .{ .path = sh.cwd }, .environ_map = &env, .stdin = .ignore });
        const pid: u32 = if (windows) Job.GetProcessId(child.id.?) else @intCast(child.id.?);
        // After pid reuse only the new job can be addressed by that id.
        for (sh.jobs.items, 0..) |old, index| if (old.pid == pid) {
            sh.jobs.orderedRemove(index).detach();
            break;
        };
        sh.jobs.appendAssumeCapacity(.{ .pid = pid, .child = child });
        try sh.vars.put(sh.a, "apid", try sh.one(try std.fmt.allocPrint(sh.a, "{d}", .{pid})));
    }

    // Xread and Xwrite push a redirection for the duration of the
    // command. Builtins and functions must still execute in this shell.
    fn redirected(sh: *Shell, words: Words, streams: Streams) anyerror!void {
        const saved = sh.streams;
        const out = sh.out;
        defer {
            sh.streams = saved;
            sh.out = out;
        }
        sh.streams = streams;
        var buf: [4096]u8 = undefined;
        var writer: Io.File.Writer = undefined;
        var discard: Io.Writer.Discarding = undefined;
        switch (streams[1]) {
            .inherit => {},
            .pipe => sh.out = sh.capture.?,
            .file => |file| {
                writer = .initStreaming(file, sh.io, &buf);
                sh.out = &writer.interface;
            },
            .close, .ignore => {
                discard = .init(&buf);
                sh.out = &discard.writer;
            },
        }
        try sh.command(words);
        try sh.out.flush();
    }

    fn pipeline(sh: *Shell, words: Words, expanded: ?Words, explicit_exec: bool) anyerror!void {
        try sh.out.flush();
        var child_env: ?Env = null;
        var relays: Io.Group = .init;
        defer relays.cancel(sh.io);
        // Windows spawn reopens stdin. Keep the exclusive temporary
        // names until all child handles close, including on error paths.
        var here_paths: std.ArrayList(Str) = .empty;
        defer for (here_paths.items) |path| Io.Dir.cwd().deleteFile(sh.io, path) catch {};
        var children: std.ArrayList(std.process.Child) = .empty;
        defer for (children.items) |*child| child.kill(sh.io);
        // Ordinary pipelines only need the previous child's stdout. An
        // explicit pipe can also share an outer stage's destination with
        // several writers, so prepare their endpoints before spawning.
        var routes: std.ArrayList(PipeRoute) = .empty;
        defer for (routes.items) |*route| route.close(sh.io);
        var capture: PipeRoute = .{};
        defer capture.close(sh.io);
        if (expanded == null) for (words) |word| {
            if (!std.mem.startsWith(u8, word, "|[")) continue;
            var tail = words;
            while (tail.len > 0) {
                const n = try separator(tail, &.{"|"});
                if (n == tail.len) break;
                try routes.append(sh.a, try PipeRoute.parse(tail[n]));
                tail = tail[n + 1 ..];
                if (tail.len == 0) return error.Syntax;
            }
            break;
        };
        const routed = routes.items.len != 0;
        if (routed and sh.capture != null) try capture.open();
        for (routes.items) |*route| try route.open();
        var rest = words;
        while (rest.len > 0) {
            const end = try separator(rest, &.{"|"});
            const more = end < rest.len;
            var argv: std.ArrayList(Str) = .empty;
            var opened: std.ArrayList(Io.File) = .empty;
            defer for (opened.items) |file| file.close(sh.io);
            var streams = sh.streams;
            const stage = children.items.len;
            const scoped = expanded == null and stage == 0 and !more;
            if (!routed) {
                if (stage != 0) streams[0] = .inherit;
                if (more) streams[1] = .pipe;
            }
            const incoming = if (routed and stage != 0) &routes.items[stage - 1] else null;
            if (routed) {
                if (capture.output) |file| {
                    for (streams[1..]) |*stream| {
                        if (stream.* == .pipe) stream.* = .{ .file = file };
                    }
                }
                // rc parses pipelines left-to-right. Outer pipes apply
                // first and inner pipes override individual descriptors.
                var n = routes.items.len;
                while (n > stage) {
                    n -= 1;
                    const route = routes.items[n];
                    streams[route.writer] = .{ .file = route.output.? };
                }
                if (incoming) |route| {
                    streams[route.reader] = if (windows) .inherit else .{ .file = route.input.? };
                }
            }
            if (expanded) |values| try argv.appendSlice(sh.a, values);
            var i: usize = if (expanded != null) end else 0;
            while (i < end) : (i += 1) {
                const word = rest[i];
                const op = arrow(word);
                if (is(op, &.{ "<", "<<", ">", ">>" })) {
                    const redir = try Redirect.parse(word);
                    if (redir.close) {
                        streams[redir.fd] = .close;
                        continue;
                    }
                    if (redir.source) |source| {
                        // A duplicate refers to the stream as it exists now,
                        // even if another arrow later changes its source.
                        if (source == redir.fd) continue;
                        streams[redir.fd] = if (streams[source] == .inherit)
                            .{ .file = if (source == 1) Io.File.stdout() else Io.File.stderr() }
                        else
                            streams[source];
                        continue;
                    }
                    i += 1;
                    if (i >= end or is(arrow(rest[i]), &.{ "<", "<<", ">", ">>" })) return error.Syntax;
                    if (eq(op, "<<")) {
                        const body = rest[i];
                        if (body.len == 0 or body[0] != 0) return error.BadRedirect;
                        const tmp = if (windows)
                            sh.env.get("TEMP") orelse sh.env.get("TMP") orelse sh.env.get("TMPDIR") orelse return error.FileNotFound
                        else
                            sh.env.get("TMPDIR") orelse "/tmp";
                        const path = try std.fs.path.join(sh.a, &.{ tmp, "rc-here-XXXXXXXXXXXX" });
                        try opened.ensureUnusedCapacity(sh.a, 1);
                        if (windows) try here_paths.ensureUnusedCapacity(sh.a, 1);
                        const file = try @import("path.zig").opentemp(sh.io, Io.Dir.cwd(), path, .{ .remove_on_close = !windows });
                        opened.appendAssumeCapacity(file);
                        if (windows) here_paths.appendAssumeCapacity(path);
                        try file.writeStreamingAll(sh.io, body[1..]);
                        try sh.io.vtable.fileSeekTo(sh.io.userdata, file, 0);
                        streams[redir.fd] = .{ .file = file };
                        continue;
                    }
                    const paths = try sh.expandAll(rest[i .. i + 1]);
                    if (paths.len != 1) return error.BadRedirect;
                    const path = try std.fs.path.resolve(sh.a, &.{ sh.cwd, paths[0] });
                    try opened.ensureUnusedCapacity(sh.a, 1);
                    const append = eq(op, ">>");
                    const file = if (eq(op, "<")) try Io.Dir.cwd().openFile(sh.io, path, .{}) else try Io.Dir.cwd().createFile(sh.io, path, .{ .truncate = !append });
                    opened.appendAssumeCapacity(file);
                    streams[redir.fd] = .{ .file = file };
                    if (append) try sh.io.vtable.fileSeekTo(sh.io.userdata, file, try file.length(sh.io));
                } else {
                    const len = try separator(rest[i..end], &.{ "<", "<<", ">", ">>" });
                    const chunk = rest[i..][0..len];
                    try argv.appendSlice(sh.a, if (scoped) chunk else try sh.expandAll(chunk));
                    i += len - 1;
                }
            }
            if (scoped) return sh.redirected(argv.items, streams);
            var cmd_args = argv.items;
            // Pipeline stages bypass simple dispatch.
            if (expanded == null and cmd_args.len > 1 and eq(cmd_args[0], "builtin"))
                cmd_args = cmd_args[1..];
            const stage_exec = expanded == null and cmd_args.len != 0 and eq(cmd_args[0], "exec");
            if (stage_exec) cmd_args = cmd_args[1..];
            if (cmd_args.len == 0) return sh.commandError("empty argument list");
            // Only the last pipeline stage runs in this shell.
            const replace = (explicit_exec or stage_exec) and !more;
            const previous = children.getLastOrNull();
            const pipe = if (incoming) |route| route.input else if (previous) |p| p.stdout else null;
            try children.ensureUnusedCapacity(sh.a, 1);
            const bridge = windows and pipe != null and streams[0] == .inherit;
            if (streams[0] == .inherit and previous != null and (!routed or windows)) {
                streams[0] = if (bridge) .pipe else if (pipe) |f| .{ .file = f } else .ignore;
            }
            const stderr_pipe = streams[2] == .pipe;
            const merge = stderr_pipe and streams[1] == .pipe;
            var forward: [2]?Io.File = .{ null, null };
            if (windows) {
                // Windows spawn reopens .file, which fails for anonymous
                // pipes and loses shared offsets for duplicated files.
                for (streams[1..], 0..) |*stream, index| {
                    if (stream.* == .file) {
                        forward[index] = stream.file;
                        stream.* = .pipe;
                    }
                }
            } else if (merge) {
                // POSIX spawn applies stdout before stderr.
                streams[2] = .{ .file = Io.File.stdout() };
            } else if (streams[2] == .file and streams[2].file.handle == Io.File.stdout().handle and streams[1] != .inherit) {
                // Preserve the original stdout for >[2=1] >file.
                try opened.ensureUnusedCapacity(sh.a, 1);
                const saved = try @import("fileio.zig").p9dup(Io.File.stdout(), null);
                opened.appendAssumeCapacity(saved);
                const p = std.posix;
                if (p.errno(p.system.fcntl(saved.handle, p.F.SETFD, @as(usize, p.FD_CLOEXEC))) != .SUCCESS) return error.CloseOnExec;
                streams[2] = .{ .file = saved };
            }
            if (child_env == null) child_env = try sh.environment();
            var child = sh.spawn(cmd_args, .{
                .cwd = .{ .path = sh.cwd },
                .argv = cmd_args,
                .environ_map = &child_env.?,
                .stdin = streams[0],
                .stdout = streams[1],
                .stderr = streams[2],
            }) catch |err| {
                const message = @import("metadata.zig").errorText(err);
                std.debug.print("{s}: {s}\n", .{ cmd_args[0], message });
                // execexec returns on failure without setting status.
                if (!replace) {
                    sh.status = 1;
                    sh.status_words = null;
                }
                return;
            };
            if (replace) sh.exiting = true;
            errdefer child.kill(sh.io);
            if (windows) {
                const handles = [2]*?Io.File{ &child.stdout, &child.stderr };
                for (forward, handles) |dest, source| {
                    const file = dest orelse continue;
                    try sh.forwardOutput(&relays, source, file);
                }
                if (merge) {
                    const pair = try @import("fileio.zig").p9pipe();
                    defer pair[1].close(sh.io);
                    errdefer pair[0].close(sh.io);
                    for (handles) |source| try sh.forwardOutput(&relays, source, pair[1]);
                    child.stdout = pair[0];
                }
            }
            if (stderr_pipe and !merge) {
                child.stdout = child.stderr;
                child.stderr = null;
            }
            if (pipe) |f| {
                if (bridge) {
                    try relays.concurrent(sh.io, relay, .{ sh.io, f, child.stdin.? });
                    child.stdin = null;
                } else f.close(sh.io);
                if (incoming) |route| route.input = null else children.items[stage - 1].stdout = null;
            }
            if (routed and more) {
                routes.items[stage].output.?.close(sh.io);
                routes.items[stage].output = null;
            }
            children.appendAssumeCapacity(child);
            rest = rest[@min(end + 1, rest.len)..];
        }
        sh.status = 0;
        sh.status_words = null;
        if (sh.capture != null and children.items.len != 0) {
            if (capture.output) |writer| {
                writer.close(sh.io);
                capture.output = null;
            }
            if (capture.input orelse children.items[children.items.len - 1].stdout) |file| {
                var buf: [4096]u8 = undefined;
                var r = file.readerStreaming(sh.io, &buf);
                _ = try r.interface.streamRemaining(sh.capture.?);
            }
        }
        try relays.await(sh.io);
        for (children.items, 0..) |*child, index| {
            const term = try child.wait(sh.io);
            // An exec on the right replaces the shell. Reap earlier
            // stages without folding their statuses into its exit code.
            if (sh.exiting and index + 1 < children.items.len) continue;
            if (index + 1 == children.items.len) {
                // The left subtree runs in a child shell. Only the rightmost
                // command can trigger -e in this shell.
                if (sh.check_errors and !term.success()) sh.exiting = true;
                if (index != 0) {
                    const right: u8 = switch (term) {
                        .exited => |code| code,
                        else => 1,
                    };
                    const left = if (sh.status == 0) "" else try std.fmt.allocPrint(sh.a, "{d}", .{sh.status});
                    sh.status_words = try sh.one(if (right == 0) try std.mem.concat(sh.a, u8, &.{ left, "|" }) else try std.fmt.allocPrint(sh.a, "{s}|{d}", .{ left, right }));
                }
            }
            if (!term.success()) sh.status = switch (term) {
                .exited => |code| code,
                else => 1,
            };
        }
    }
};

fn interactive(sh: *Shell) !void {
    // Avoid reading past a command into input intended for its children.
    var byte: [1]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(sh.io, &byte);
    const r = &input.interface;
    var source = Io.Writer.Allocating.init(sh.a);
    var reading_here = false;
    while (!sh.exiting) {
        try sh.out.flush();
        const prompts = try sh.get("prompt");
        const which: usize = @intFromBool(source.written().len != 0);
        if (which < prompts.len) std.debug.print("{s}", .{prompts[which]});
        const eof = if (r.streamDelimiter(&source.writer, '\n')) |_| blk: {
            r.toss(1);
            break :blk false;
        } else |err| switch (err) {
            error.EndOfStream => true,
            else => return err,
        };
        if (eof and source.written().len == 0) break;
        const words = sh.parseScript(source.written(), "/dev/stdin", true, !eof) catch |err| switch (err) {
            error.UnclosedQuote, error.UnclosedHere => {
                if (eof) return err;
                reading_here = err == error.UnclosedHere;
                try source.writer.writeByte('\n');
                continue;
            },
            else => return err,
        };
        if (words == null) {
            source = Io.Writer.Allocating.init(sh.a);
            if (eof) break;
            continue;
        }
        var depth: i32 = 0;
        for (words.?) |word| {
            if (is(word, &.{ "(", "{" })) depth += 1;
            if (is(word, &.{ ")", "}" })) depth -= 1;
        }
        if (!eof and (depth > 0 or awaitsBody(words.?))) {
            try source.writer.writeByte(if (depth > 0) '\n' else ' ');
            continue;
        }
        sh.eval(words.?) catch |err| {
            std.debug.print("rc: {s}\n", .{@errorName(err)});
            sh.status = 1;
        };
        if (sh.command_error) {
            sh.command_error = false;
            sh.exiting = false;
        }
        sh.reap();
        // Function bodies and variable names borrow their source text.
        source = Io.Writer.Allocating.init(sh.a);
        if (eof and !reading_here) break;
        reading_here = false;
    }
    try sh.out.flush();
}

pub fn run(io: Io, alloc: Alloc, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var sh = Shell{ .cwd = try std.process.currentPathAlloc(io, a), .bin = std.process.executableDirPathAlloc(io, a) catch null, .a = a, .io = io, .env = Env.init(a), .out = out };
    defer for (sh.jobs.items) |job| job.detach();
    try sh.env.putAll(env);
    var args = argv;
    var code: ?Str = null;
    var tty: ?bool = null;
    flags: while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, i| {
            sh.flags[flag] = true;
            switch (flag) {
                'i' => tty = true,
                'I' => tty = false,
                'l', 'p', 'e' => {},
                'c' => {
                    if (i < arg.len) code = arg[i..] else {
                        if (args.len == 0) return error.Usage;
                        code = args[0];
                        args = args[1..];
                    }
                    break :flags;
                },
                else => return error.Usage,
            }
        }
    }
    const talk = tty orelse (args.len == 0 and code == null and try Io.File.stdin().isTty(io));
    sh.flags['i'] = talk;
    const home = env.get("home") orelse env.get("HOME") orelse env.get("USERPROFILE") orelse "/";
    try sh.vars.put(a, "home", try sh.one(home));
    try sh.vars.put(a, "ifs", try sh.one(env.get("ifs") orelse " \t\n"));
    const prompt = try a.alloc(Str, 2);
    prompt[0] = env.get("prompt") orelse "% ";
    prompt[1] = "\t";
    try sh.vars.put(a, "prompt", prompt);
    try sh.setPath(if (sh.flags['p']) "/bin" ++ &[_]u8{std.fs.path.delimiter} ++ "/usr/bin" else env.get("PATH") orelse "");
    sh.custom_path = sh.flags['p'];
    const root = env.get("PLAN9") orelse if (sh.bin) |bin| std.fs.path.dirname(bin) orelse "." else ".";
    const rcname = try std.fs.path.join(a, &.{ root, "bin", "rc" });
    try sh.vars.put(a, "rcname", try sh.one(rcname));
    var name: Str = "/dev/stdin";
    if (code) |s| {
        try sh.vars.put(a, "cflag", try sh.one(s));
        name = try std.fs.path.join(a, &.{ root, "rcmain" });
    } else if (args.len > 0) {
        name = args[0];
        code = try Io.Dir.cwd().readFileAlloc(io, name, a, .unlimited);
        args = args[1..];
    }
    const positional = try a.alloc(Str, args.len);
    for (args, 0..) |arg, i| positional[i] = arg;
    try sh.vars.put(a, "*", positional);
    try sh.vars.put(a, "0", try sh.one(name));
    if (sh.flags['l']) {
        const profile = try std.fs.path.join(a, &.{ home, "lib", "profile" });
        if (Io.Dir.cwd().readFileAlloc(io, profile, a, .unlimited)) |data| {
            try sh.evalScript(data, profile);
            if (sh.exiting) return sh.exitCode();
            sh.status = 0;
        } else |err| switch (err) {
            error.FileNotFound, error.AccessDenied => {},
            else => return err,
        }
    }
    sh.check_errors = sh.flags['e'];
    if (code) |src| try sh.evalScript(src, if (sh.flags['c']) null else name);
    if (talk and !sh.flags['c']) try interactive(&sh) else if (code == null) {
        var buf: [4096]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        try sh.evalScript(try input.interface.allocRemaining(a, .unlimited), name);
    }
    return sh.exitCode();
}
test "rc lists, quotes, control flow, functions and positional arguments" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const code = "x=(a b); fn show { result=$1^'!'; whatis result }; for(i in $x) show $i; if (~ $2 b*) { result=($#x $x(2) 'it''s'); whatis result }";
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, &Env.init(std.testing.allocator), &.{ "-c", code, "a", "bee" }, &out));
    try std.testing.expectEqualStrings("result=a!\nresult=b!\nresult=(2 b 'it''s')\n", out.buffered());
}

test "rc descriptor redirects consume only an adjacent bracket specification" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var issue: RedirectIssue = .{};
    const words = try tokens(a, "echo err >[1=2]suffix >>[2]log <[0]input > [1=2] '>[1=2]'", true, &issue);
    const expected = [_]Str{ "echo", "err", ">[1=2]", "suffix", ">>[2]", "log", "<[0]", "input", ">", "[1=2]", "'>[1=2]'" };
    try t.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqual(Redirect{ .fd = 1, .source = 2 }, try Redirect.parse(words[2]));
    try t.expectEqual(Redirect{ .fd = 2 }, try Redirect.parse(words[4]));
    try t.expectEqual(Redirect{ .fd = 2, .close = true }, try Redirect.parse(">[2=]"));
    for ([_]Str{ ">[1=2", ">[a]", ">[1=-1]", ">[1=2=1]", ">[]", "|[2=]", "echo >", "echo >;" }) |bad|
        try t.expectError(error.RedirectSyntax, tokens(a, bad, true, &issue));
    try t.expectError(error.BadRedirect, tokens(a, ">[2=3]", true, &issue));
}

test "rc subscripts bound decimal ranges before slicing" {
    const values: Words = &.{ "one", "two", "three" };
    const t = std.testing;
    try t.expectEqualStrings("two", subwords(values, "02tail")[0]);
    try t.expectEqual(2, subwords(values, "2-3suffix").len);
    try t.expectEqual(2, subwords(values, "2-").len);
    try t.expectEqual(3, subwords(values, "1-999999999999999999999999").len);
    for ([_]Str{ "", "0-2", "-2", "2-1", "1-a", "4-", "999999999999999999999999" }) |index|
        try t.expectEqual(0, subwords(values, index).len);
}

test "rc pipe descriptor grammar follows the reference lexer" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var issue: RedirectIssue = .{};
    const words = try tokens(arena.allocator(), "a|[2]b |[2=0]\nc |[0=2] d | [2] e", true, &issue);
    try t.expectEqualStrings("|[2]", words[1]);
    try t.expectEqualStrings("b", words[2]);
    try t.expectEqualStrings("c", words[4]);
    try t.expectEqual(PipeRoute{ .writer = 2 }, try PipeRoute.parse(words[1]));
    try t.expectEqual(PipeRoute{ .reader = 2, .writer = 0 }, try PipeRoute.parse(words[3]));
    try t.expectEqual(PipeRoute{ .writer = 2 }, try PipeRoute.parse(words[5]));
    try t.expectEqualStrings("|", words[7]);
    try t.expectEqualStrings("[2]", words[8]);
}
