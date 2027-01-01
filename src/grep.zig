const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const errorText = @import("metadata.zig").errorText;
const fmtString = @import("utf.zig").fmtString;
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

    pattern_line: usize = 1,
    pattern_file: ?Str = null,

    fn add(g: *Grep, data: Str) !void {
        var reader = Io.Reader.fixed(data);
        try g.readPatterns(&reader);
    }

    // Read one expression at a time. Newlines inside brackets are data,
    // while a leading star makes the rest of the physical line literal.
    // Unescaped NUL ends this parse without consuming the next pattern.
    fn readPatterns(g: *Grep, reader: *Io.Reader) !void {
        const first = g.patterns.items.len;
        while (true) {
            var bytes: std.ArrayList(u8) = .empty;
            var class = false;
            var escaped = false;
            var literal = false;
            const newline = while (true) {
                const c = reader.takeByte() catch 0;
                if (c == 0 and (!escaped or class or g.pattern_file == null)) break false;
                if (c == '\n' and !class) break true;
                if (bytes.items.len == 0) literal = c == '*';
                if (!literal) {
                    if (!escaped) switch (c) {
                        '[' => class = true,
                        ']' => class = false,
                        else => {},
                    };
                    escaped = !escaped and c == '\\';
                }
                try bytes.append(g.arena, if (g.flags['i']) std.ascii.toLower(c) else c);
            };
            const line = bytes.items;
            const next = @intFromBool(newline);
            if (line.len == 0 or (newline and std.mem.eql(u8, line, "\\"))) {
                g.pattern_line += next;
                if (g.patterns.items.len == first) return error.InvalidPattern;
                if (newline) continue;
                return;
            }
            if (std.mem.eql(u8, line, "*")) {
                g.pattern_line += next;
                return error.InvalidPattern;
            }
            const pat: Pattern = if (line[0] == '*')
                .{ .literal = line[1..] }
            else blk: {
                const escapes = line.len - std.mem.trimEnd(u8, line, "\\").len;
                const source = if (escapes % 2 == 0) line else if (next != 0)
                    line[0 .. line.len - 1]
                else if (g.pattern_file != null)
                    try std.mem.concat(g.arena, u8, &.{ line, "\x00" })
                else
                    try std.mem.concat(g.arena, u8, &.{ line[0 .. line.len - 1], "[]" });
                var offset: usize = 0;
                const matcher = Matcher.initAt(g.arena, source, .{ .grep = true, .grep_continuation = g.patterns.items.len != first }, &offset) catch |err| {
                    g.pattern_line += std.mem.countScalar(u8, source[0..offset], '\n');
                    if (offset == source.len and err != error.GrepStackOverflow) g.pattern_line += next;
                    return err;
                };
                break :blk .{ .expression = matcher };
            };
            try g.patterns.append(g.arena, pat);
            g.pattern_line += std.mem.countScalar(u8, line, '\n') + next;
            if (!newline) return;
        }
    }

    fn selected(g: *Grep, line: Str, first: bool) !bool {
        // Each expression must consume the line even after a hit, since
        // other patterns may be partway through a cross-line match.
        var hit = false;
        for (g.patterns.items) |*p| {
            const ok = switch (p.*) {
                .literal => |text| std.mem.find(u8, line, text) != null,
                .expression => |*m| try m.grepLine(line, first),
            };
            hit = hit or ok;
        }
        return hit != g.flags['v'];
    }

    fn scan(g: *Grep, alloc: Allocator, source: anytype, name: Str, stdin: bool, out: *Io.Writer) !bool {
        const file = @TypeOf(source) == *Io.File.Reader;
        const input = if (file) &source.interface else source;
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
            var previous: usize = 0;
            const nl = while (true) {
                previous = line.written().len;
                _ = input.peekByte() catch |err| {
                    if (err == error.EndOfStream) break false;
                    if (file and err == error.ReadFailed) {
                        readError(name, source.err orelse return err);
                        // A failed read ends just this file. Preserve matches
                        // and omit the final count and file-name summaries.
                        return count != 0;
                    }
                    return err;
                };
                const bytes = input.buffered();
                const end = std.mem.findScalar(u8, bytes, '\n');
                try line.writer.writeAll(bytes[0 .. end orelse bytes.len]);
                input.toss(if (end) |n| n + 1 else bytes.len);
                if (end != null) break true;
            };
            const text = line.written();
            if (!nl and text.len == 0) break;
            num += 1;
            const subject = if (flags['i']) blk: {
                try lower.resize(alloc, text.len);
                break :blk std.ascii.lowerString(lower.items, text);
            } else text;
            if (!try g.selected(subject, num == 1)) {
                if (num % 512 == 0) try out.flush();
                continue;
            }
            count += 1;
            if (!print) continue;
            if (g.tag) try out.print("{f}:", .{fmtString(name)});
            if (flags['n']) try out.print("{d}: ", .{num});
            // The pinned scanner keeps the first 16 KiB of a partial line
            // and the bytes of the final read. Matching sees the full line.
            try out.writeAll(text[0..@min(previous, 16 * 1024)]);
            try out.writeAll(text[previous..]);
            if (nl or g.tag) try out.writeByte('\n');
            if (flags['b'] != stdin or num % 512 == 0) try out.flush();
        }
        if (flags['c']) {
            if (g.tag) try out.print("{f}:", .{fmtString(name)});
            try out.print("{d}\n", .{count});
        }
        if (if (count == 0) flags['L'] else flags['l']) try out.print("{f}\n", .{fmtString(name)});
        try out.flush();
        return count != 0;
    }
};

fn less(_: void, a: [:0]const u8, b: [:0]const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Arguments = std.ArrayList([:0]const u8);

fn sources(io: Io, alloc: Allocator, files: *Arguments) !void {
    const first = files.items.len;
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
            try files.append(alloc, try alloc.dupeSentinel(u8, s, 0));
            break;
        }
    }
    std.mem.sort([:0]const u8, files.items[first..], {}, less);
}

// Keep the wrapper's option pass separate from grep's. For example, -e
// consumes the following word only after g has inserted its "--".
fn expand(io: Io, a: Allocator, argv: []const [:0]const u8) !?[]const [:0]const u8 {
    var args: Arguments = .empty;
    try args.append(a, "-n");
    var rest = argv;
    while (rest.len != 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const flag = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        try args.append(a, flag);
    }
    if (rest.len == 0) return null;
    try args.append(a, "--");
    try args.appendSlice(a, rest);
    if (rest.len == 1) try sources(io, a, &args);
    // The empty final input forces filenames and participates in -c/-L.
    try args.append(a, "/dev/null");
    return args.items;
}

fn patternError(g: *Grep, err: anyerror) !u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const diagnostic: Str = switch (err) {
        error.GrepClassTooLong => "class too long",
        error.GrepClassLength => "length",
        else => {
            const reason: Str = if (err == error.GrepStackOverflow) "yacc stack overflow" else "syntax error";
            if (g.pattern_file) |file| {
                std.debug.print("grep: {f}:{d}: {s}\n", .{ fmtString(file), g.pattern_line, reason });
            } else std.debug.print("grep: {s}\n", .{reason});
            return 1;
        },
    };
    std.debug.print("grep: internal error: {s}\n", .{diagnostic});
    return 1;
}

fn usage() u8 {
    std.debug.print("usage: grep [-bchiLlnsv] [-e pattern] [-f patternfile] [file ...]\n", .{});
    return 1;
}

fn openError(path: Str, err: anyerror) void {
    std.debug.print("grep: can't open {f}: {s}\n", .{ fmtString(path), errorText(err) });
}

fn readError(path: Str, err: anyerror) void {
    std.debug.print("grep: read error on {f}: {s}\n", .{ fmtString(path), errorText(err) });
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, shorthand: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Grep{ .arena = a };
    var args = if (shorthand) try expand(io, a, argv) orelse {
        std.debug.print("usage: g [flags] pattern [files]\n", .{});
        return 1;
    } else argv;
    // getrec keeps using the last -f stream for subsequent -e options.
    var pattern_buf: [8192]u8 = undefined;
    var patterns: ?Io.File.Reader = null;
    defer if (patterns) |*r| r.file.close(io);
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
                g.pattern_line = 0;
                if (flag == 'f') {
                    g.pattern_file = value;
                    g.pattern_line = 1;
                    if (patterns) |*r| r.file.close(io);
                    patterns = null;
                    const file = Io.Dir.cwd().openFile(io, value, .{}) catch |err| {
                        if (err == error.IsDir) return patternError(&g, error.InvalidPattern);
                        openError(value, err);
                        return 1;
                    };
                    patterns = file.readerStreaming(io, &pattern_buf);
                }
                const result = if (patterns) |*r| g.readPatterns(&r.interface) else g.add(value);
                result catch |err| return patternError(&g, err);
                break;
            },
            else => return usage(),
        };
    }
    if (g.patterns.items.len == 0) {
        if (args.len == 0) return usage();
        g.add(args[0]) catch |err| return patternError(&g, err);
        args = args[1..];
    }
    if (patterns) |*r| r.file.close(io);
    patterns = null;
    g.tag = !g.flags['h'] and args.len > 1;
    var buf: [16384]u8 = undefined;
    var found = false;
    if (args.len == 0) {
        var input = Io.File.stdin().readerStreaming(io, &buf);
        found = try g.scan(alloc, &input, "stdin", true, out);
    }
    for (args) |name| {
        if (std.mem.eql(u8, name, "/dev/null")) {
            var empty = Io.Reader.fixed("");
            _ = try g.scan(alloc, &empty, name, false, out);
            continue;
        }
        const file = Io.Dir.cwd().openFile(io, name, .{}) catch |err| {
            if (err == error.IsDir) readError(name, err) else openError(name, err);
            continue;
        };
        defer file.close(io);
        var input = file.readerStreaming(io, &buf);
        const hit = try g.scan(alloc, &input, name, false, out);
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

test "grep carries partial matches across lines and resets at each file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grep{ .arena = arena.allocator() };
    try g.add("*a\na$^b");
    try std.testing.expect(try g.selected("a", true));
    try std.testing.expect(try g.selected("b", false));
    try std.testing.expect(!try g.selected("b", false));
    try std.testing.expect(try g.selected("a", false));
    try std.testing.expect(!try g.selected("b", true));
}
