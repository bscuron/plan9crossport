// Scanner for the lexical rules in src/cmd/delatex.lx.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn emailChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const Mode = enum { normal, math, display, tag, verb, bracket };

fn scanLine(a: Allocator, data: Str, mode: *Mode, out: *Io.Writer) !void {
    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(a);
    var i: usize = 0;
    var email_end: usize = 0;
    while (i < data.len) {
        const c = data[i];
        switch (mode.*) {
            .normal => {},
            .math, .display => {
                // The backslash consumes its following byte even when
                // that byte is another backslash before a closing token.
                const close: u8 = if (mode.* == .math) ')' else ']';
                i += 1;
                if (c == '\\' and i < data.len) {
                    if (data[i] == close) mode.* = .normal;
                    i += 1;
                }
                continue;
            },
            .tag, .verb => {
                const close: u8 = if (mode.* == .tag) '}' else '+';
                i += (std.mem.findScalar(u8, data[i..], close) orelse return) + 1;
                mode.* = .normal;
                continue;
            },
            .bracket => {
                i += (std.mem.findScalar(u8, data[i..], ']') orelse return) + 1;
                if (i < data.len and data[i] == '[') {
                    i += 1;
                } else if (i < data.len and data[i] == '{') {
                    i += 1;
                    mode.* = .tag;
                } else mode.* = .normal;
                continue;
            },
        }

        // yymore() retains only letters preceding a discretionary hyphen.
        // The next token's own rule determines whether the result is printed.
        if (c == '\'') {
            i += 1;
            continue;
        }
        if (c == '%') return;
        if (emailChar(c)) {
            if (i >= email_end) {
                email_end = i;
                while (email_end < data.len and emailChar(data[email_end])) email_end += 1;
                if (email_end + 1 < data.len and data[email_end] == '@' and
                    (emailChar(data[email_end + 1]) or data[email_end + 1] == '.'))
                {
                    i = email_end + 1;
                    while (i < data.len and (emailChar(data[i]) or data[i] == '.')) i += 1;
                    prefix.clearRetainingCapacity();
                    continue;
                }
            }
            if (std.ascii.isAlphabetic(c)) {
                const start = i;
                var print = false;
                while (i < data.len and std.ascii.isAlphabetic(data[i])) : (i += 1)
                    print = print or std.ascii.isLower(data[i]);
                if (std.mem.startsWith(u8, data[i..], "\\-")) {
                    try prefix.appendSlice(a, data[start..i]);
                    i += 2;
                    continue;
                }
                // The word rule admits any run of internal apostrophes.
                // Even an otherwise uppercase word then beats [A-Z]+.
                var end = i;
                while (i < data.len and (data[i] == '\'' or std.ascii.isAlphabetic(data[i]))) : (i += 1) {
                    if (data[i] != '\'') {
                        print = true;
                        end = i + 1;
                    }
                }
                if (print and end - start >= 2)
                    try out.print("{s}{s}\n", .{ prefix.items, data[start..end] });
                prefix.clearRetainingCapacity();
                continue;
            }
        }
        prefix.clearRetainingCapacity();
        i += 1;
        if (c != '\\') continue;
        if (i == data.len) return;
        if (data[i] == '(' or data[i] == '[') {
            mode.* = if (data[i] == '(') .math else .display;
            i += 1;
            continue;
        }
        const first = i;
        while (i < data.len and std.ascii.isAlphabetic(data[i])) i += 1;
        if (i == first) {
            i += 1;
            continue;
        }
        if (i == data.len) return;
        const name = data[first..i];
        if (data[i] == '+' and std.mem.eql(u8, name, "verb")) {
            mode.* = .verb;
            i += 1;
        } else if (data[i] == '[' and
            (std.mem.eql(u8, name, "documentclass") or std.mem.eql(u8, name, "usepackage")))
        {
            mode.* = .bracket;
            i += 1;
        } else if (data[i] == '{') {
            for ([_]Str{ "begin", "bibitem", "bibliography", "bibstyle", "cite", "end", "include", "includeonly", "input", "label", "pageref", "ref", "documentclass", "usepackage" }) |command| {
                if (std.mem.eql(u8, name, command)) {
                    mode.* = .tag;
                    i += 1;
                    break;
                }
            }
        }
    }
}

fn scan(a: Allocator, input: *Io.Reader, out: *Io.Writer) !void {
    var mode: Mode = .normal;
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(a);
    while (true) {
        if (input.bufferedLen() == 0) input.fillMore() catch break;
        const chunk = input.buffered();
        // Lex treats NUL as end-of-input, even on a still-open pipe.
        const end = std.mem.findAny(u8, chunk, "\n\x00") orelse {
            try partial.appendSlice(a, chunk);
            input.toss(chunk.len);
            continue;
        };
        if (partial.items.len == 0) {
            try scanLine(a, chunk[0..end], &mode, out);
        } else {
            try partial.appendSlice(a, chunk[0..end]);
            try scanLine(a, partial.items, &mode, out);
            partial.clearRetainingCapacity();
        }
        if (chunk[end] == 0) return;
        input.toss(end + 1);
    }
    if (partial.items.len != 0) try scanLine(a, partial.items, &mode, out);
}

pub fn run(io: Io, alloc: Allocator, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var buf: [8192]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch {
            std.debug.print("can't open {s}\n", .{args[i]});
            return 1;
        };
        defer if (args.len != 0) f.close(io);
        var r = f.readerStreaming(io, &buf);
        try scan(alloc, &r.interface, out);
    }
    return 0;
}

test "delatex strips tags, comments, equations and email addresses" {
    var buf: [200]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var input = Io.Reader.fixed("\\documentclass[a4]{article}\nA hy\\-phen isn't ABC test@example.com \\(hidden\\) word % ignored");
    try scan(std.testing.allocator, &input, &w);
    try std.testing.expectEqualStrings("hyphen\nisn't\nword\n", w.buffered());
}

test "delatex safely skips unescaped dollar signs inside display math" {
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var input = Io.Reader.fixed("before \\[ math $ more \\] after");
    try scan(std.testing.allocator, &input, &w);
    try std.testing.expectEqualStrings("before\nafter\n", w.buffered());
}
