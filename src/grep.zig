const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Matcher = @import("regexp.zig").Matcher;

const Pattern = union(enum) {
    literal: Str,
    expression: Matcher,
};

const Grep = struct {
    arena: Allocator,
    flags: [256]bool = @splat(false),
    patterns: std.ArrayList(Pattern) = .empty,
    tag: bool = false,

    fn add(g: *Grep, data: Str) !void {
        if (data.len == 0 or data[0] == '\n') return error.InvalidPattern;
        const s = if (g.flags['i']) try std.ascii.allocLowerString(g.arena, data) else data;
        var lines = std.mem.tokenizeScalar(u8, s, '\n');
        while (lines.next()) |line| {
            const pat: Pattern = if (line[0] == '*')
                .{ .literal = line[1..] }
            else
                .{ .expression = try Matcher.init(g.arena, line, .{}) };
            try g.patterns.append(g.arena, pat);
        }
    }

    fn selected(g: *Grep, line: Str) !bool {
        for (g.patterns.items) |*p| {
            const ok = switch (p.*) {
                .literal => |text| std.mem.find(u8, line, text) != null,
                .expression => |*m| try m.matches(line),
            };
            if (ok) return !g.flags['v'];
        }
        return g.flags['v'];
    }

    fn scan(g: *Grep, alloc: Allocator, input: *Io.Reader, name: Str, stdin: bool, out: *Io.Writer) !bool {
        var line = Io.Writer.Allocating.init(alloc);
        defer line.deinit();
        var lower: std.ArrayList(u8) = .empty;
        defer lower.deinit(alloc);
        const flags = &g.flags;
        const print = !flags['c'] and !flags['l'] and !flags['L'] and !flags['s'];
        var count: usize = 0;
        var num: usize = 0;
        while (true) {
            line.clearRetainingCapacity();
            _ = try input.streamDelimiterEnding(&line.writer, '\n');
            const nl = input.bufferedLen() != 0;
            const text = line.written();
            if (nl) input.toss(1) else if (text.len == 0) break;
            num += 1;
            const subject = if (flags['i']) blk: {
                try lower.resize(alloc, text.len);
                break :blk std.ascii.lowerString(lower.items, text);
            } else text;
            if (!try g.selected(subject)) continue;
            count += 1;
            if (!print) continue;
            if (g.tag) try out.print("{s}:", .{name});
            if (flags['n']) try out.print("{d}: ", .{num});
            try out.writeAll(text);
            if (nl or g.tag) try out.writeByte('\n');
            if (flags['b'] != stdin) try out.flush();
        }
        if (flags['c']) {
            if (g.tag) try out.print("{s}:", .{name});
            try out.print("{d}\n", .{count});
        }
        if (if (count == 0) flags['L'] else flags['l']) try out.print("{s}\n", .{name});
        try out.flush();
        return count != 0;
    }
};

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sources(io: Io, alloc: Allocator, files: *std.ArrayList(Str)) !void {
    var dir = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const s = entry.name;
        if (s[0] == '.' or entry.kind == .directory) continue;
        const ext = std.fs.path.extension(s);
        for ([_]Str{ ".b", ".c", ".C", ".h", ".l", ".m", ".s", ".y", ".asm", ".cc", ".cs", ".lx", ".cgi", ".pl", ".py", ".tex", ".ms", ".java", ".xy", ".go", ".goc" }) |suffix| {
            if (!std.mem.eql(u8, ext, suffix)) continue;
            const stem = s[0 .. s.len - ext.len];
            if ((std.mem.eql(u8, ext, ".c") or std.mem.eql(u8, ext, ".h")) and
                (std.mem.endsWith(u8, stem, ".tab") or std.mem.endsWith(u8, stem, ".ta"))) break;
            try files.append(alloc, try alloc.dupe(u8, s));
            break;
        }
    }
    std.mem.sort(Str, files.items, {}, less);
}

fn usage() u8 {
    std.debug.print("usage: grep [-bchiLlnsv] [-e pattern] [-f patternfile] [file ...]\n", .{});
    return 1;
}

fn openError(path: Str, err: anyerror) void {
    std.debug.print("grep: can't open {s}: {s}\n", .{ path, if (err == error.FileNotFound) "No such file or directory" else @errorName(err) });
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, shorthand: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Grep{ .arena = a };
    g.flags['n'] = shorthand;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'b', 'c', 'h', 'i', 'L', 'l', 'n', 's', 'v' => g.flags[flag] = true,
            'q' => g.flags['s'] = true,
            'E' => {},
            'e', 'f' => {
                const value = if (next < arg.len) arg[next..] else blk: {
                    if (args.len == 0) return usage();
                    const val = args[0];
                    args = args[1..];
                    break :blk val;
                };
                const data = if (flag == 'e') value else Io.Dir.cwd().readFileAlloc(io, value, a, .unlimited) catch |err| {
                    openError(value, err);
                    return 1;
                };
                g.add(data) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    std.debug.print("grep: syntax error\n", .{});
                    return 1;
                };
                break;
            },
            else => return usage(),
        };
    }
    if (g.patterns.items.len == 0) {
        if (args.len == 0) return usage();
        g.add(args[0]) catch |err| {
            if (err == error.OutOfMemory) return err;
            std.debug.print("grep: syntax error\n", .{});
            return 1;
        };
        args = args[1..];
    }
    var files: std.ArrayList(Str) = .empty;
    for (args) |name| try files.append(a, name);
    if (shorthand and files.items.len == 0) try sources(io, a, &files);
    g.tag = !g.flags['h'] and (shorthand or files.items.len > 1);
    var buf: [16384]u8 = undefined;
    var found = false;
    if (!shorthand and files.items.len == 0) {
        var input = Io.File.stdin().readerStreaming(io, &buf);
        found = try g.scan(alloc, &input.interface, "stdin", true, out);
    }
    for (files.items) |name| {
        const file = Io.Dir.cwd().openFile(io, name, .{}) catch |err| {
            openError(name, err);
            continue;
        };
        defer file.close(io);
        var input = file.readerStreaming(io, &buf);
        const hit = g.scan(alloc, &input.interface, name, false, out) catch |err| {
            if (err != error.ReadFailed) return err;
            std.debug.print("grep: read error on {s}\n", .{name});
            continue;
        };
        found = found or hit;
    }
    return @intFromBool(!found);
}

test "grep marks selected lines and preserves final unterminated input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grep{ .arena = arena.allocator() };
    g.flags['i'] = true;
    g.flags['n'] = true;
    try g.add("^foo[0-9]+$\n*a.b");
    var r = Io.Reader.fixed("foo\nFoo2\na.b");
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    try std.testing.expect(try g.scan(std.testing.allocator, &r, "stdin", false, &w.writer));
    try std.testing.expectEqualStrings("2: Foo2\n3: a.b", w.written());
}
