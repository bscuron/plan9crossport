// Scanner for the lexical rules in src/cmd/delatex.lx.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn emailChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn scan(a: Allocator, data: Str, out: *Io.Writer) !void {
    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(a);
    var i: usize = 0;
    while (i < data.len) {
        const c = data[i];
        if (c == '%') {
            i += std.mem.findScalar(u8, data[i..], '\n') orelse break;
            continue;
        }
        if (c == '\\') {
            i += 1;
            if (i >= data.len) break;
            if (data[i] == '(' or data[i] == '[') {
                const end: Str = if (data[i] == '(') "\\)" else "\\]";
                i += (std.mem.find(u8, data[i..], end) orelse break) + 2;
                continue;
            }
            const first = i;
            while (i < data.len and std.ascii.isAlphabetic(data[i])) i += 1;
            if (i == first) {
                i += 1;
                continue;
            }
            const name = data[first..i];
            if (std.mem.eql(u8, name, "verb") and i < data.len and data[i] == '+') {
                i += 1;
                i += (std.mem.findScalar(u8, data[i..], '+') orelse break) + 1;
                continue;
            }
            if (std.mem.eql(u8, name, "documentclass") or std.mem.eql(u8, name, "usepackage")) {
                while (i < data.len and data[i] == '[') i += (std.mem.findScalar(u8, data[i..], ']') orelse return) + 1;
            }
            if (i < data.len and data[i] == '{') {
                for ([_]Str{ "begin", "bibitem", "bibliography", "bibstyle", "cite", "end", "include", "includeonly", "input", "label", "pageref", "ref", "documentclass", "usepackage" }) |command| {
                    if (std.mem.eql(u8, name, command)) {
                        i += (std.mem.findScalar(u8, data[i..], '}') orelse return) + 1;
                        break;
                    }
                }
            }
            continue;
        }
        if (!emailChar(c)) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < data.len and emailChar(data[j])) j += 1;
        if (j + 1 < data.len and data[j] == '@' and (emailChar(data[j + 1]) or data[j + 1] == '.')) {
            i = j + 1;
            while (i < data.len and (emailChar(data[i]) or data[i] == '.')) i += 1;
            continue;
        }
        if (!std.ascii.isAlphabetic(c)) {
            if (std.ascii.isDigit(c)) {
                while (i < data.len and std.ascii.isDigit(data[i])) i += 1;
            } else i += 1;
            continue;
        }
        word.clearRetainingCapacity();
        var lowercase = false;
        while (i < data.len) {
            if (std.ascii.isAlphabetic(data[i])) {
                lowercase = lowercase or std.ascii.isLower(data[i]);
                try word.append(a, data[i]);
                i += 1;
            } else if (data[i] == '\'' and i + 1 < data.len and std.ascii.isAlphabetic(data[i + 1])) {
                try word.append(a, data[i]);
                i += 1;
            } else if (std.mem.startsWith(u8, data[i..], "\\-")) i += 2 else break;
        }
        if (lowercase and word.items.len >= 2) try out.print("{s}\n", .{word.items});
    }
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
        const data = try r.interface.allocRemaining(alloc, .unlimited);
        defer alloc.free(data);
        try scan(alloc, data, out);
    }
    return 0;
}

test "delatex strips tags, comments, equations and email addresses" {
    var buf: [200]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try scan(std.testing.allocator, "\\documentclass[a4]{article}\nA hy\\-phen isn't ABC test@example.com \\(hidden\\) word % ignored", &w);
    try std.testing.expectEqualStrings("hyphen\nisn't\nword\n", w.buffered());
}
