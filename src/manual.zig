const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const Pages = std.StringArrayHashMapUnmanaged(void);

fn order(_: void, a: Str, b: Str) bool {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        if (x == y) continue;
        if (x == '.' or y == '.') return x == '.';
        if (x == '-' or y == '-') return x == '-';
        return x < y;
    }
    return a.len < b.len;
}

fn look(a: Allocator, io: Io, root: Str, args: Args, out: *Io.Writer) !u8 {
    var keys: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        var words = std.mem.tokenizeAny(u8, arg, " \n");
        while (words.next()) |word| {
            const key = try a.alloc(u8, word.len);
            var n: usize = 0;
            for (word) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '_') {
                    key[n] = std.ascii.toLower(c);
                    n += 1;
                }
            }
            if (n > 0) try keys.append(a, key[0..n]);
        }
    }
    if (keys.items.len == 0) {
        std.debug.print("usage: lookman key ...\n", .{});
        return 1;
    }
    const path = try std.fs.path.join(a, &.{ root, "man", "lookman.index" });
    const data = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    var pages: Pages = .empty;
    for (keys.items, 0..) |key, i| {
        var next: Pages = .empty;
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, key)) continue;
            const pair = std.mem.cutScalarLast(u8, line, '\t') orelse continue;
            if (i == 0 or pages.contains(pair[1])) try next.put(a, pair[1], {});
        }
        pages = next;
    }
    std.mem.sort(Str, pages.keys(), {}, struct {
        fn less(_: void, x: Str, y: Str) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (pages.keys()) |name| {
        const pair = std.mem.cutScalarLast(u8, std.fs.path.basename(name), '.') orelse continue;
        try out.print("man {s} {s} # {s}({s})\n", .{ pair[1], pair[0], pair[0], pair[1] });
    }
    // The reference rc script exits with the nonempty status string "0".
    return 1;
}

pub fn run(io: Io, alloc: Allocator, configured: ?Str, search: bool, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const root = configured orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    if (search) return look(a, io, root, argv, out);
    var args = argv;
    var sections: [10]bool = @splat(false);
    var specified = false;
    var paths = false;
    var mode: @import("troff.zig").Mode = .terminal;
    while (args.len != 0) {
        const arg = args[0];
        if (std.mem.eql(u8, arg, "-w")) paths = true else if (std.mem.eql(u8, arg, "-n")) {
            paths = false;
            mode = .terminal;
        } else if (std.mem.eql(u8, arg, "-t")) {
            paths = false;
            mode = .device;
        } else if (arg.len == 1 and std.mem.findScalar(u8, "134789", arg[0]) != null) {
            sections[arg[0] - '0'] = true;
            specified = true;
        } else if (std.mem.eql(u8, arg, "--")) {
            args = args[1..];
            break;
        } else break;
        args = args[1..];
    }
    if (args.len == 0) return error.Usage;
    var pages: Pages = .empty;
    var indexes: [10]?Str = @splat(null);
    for ("134789") |sec| {
        const i = sec - '0';
        if (specified and !sections[i]) continue;
        const path = try std.fmt.allocPrint(a, "{s}/man/man{c}/INDEX", .{ root, sec });
        indexes[i] = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch continue;
    }
    for (args) |word| {
        var pattern = try @import("regexp.zig").Matcher.init(a, try std.fmt.allocPrint(a, "^{s} ", .{word}), .{});
        var found = false;
        for (indexes, 0..) |index, i| {
            var lines = std.mem.tokenizeScalar(u8, index orelse continue, '\n');
            while (lines.next()) |line| {
                if (!try pattern.matches(line)) continue;
                const pair = std.mem.cutScalar(u8, line, ' ') orelse continue;
                try pages.put(a, try std.fmt.allocPrint(a, "{s}/man/man{d}/{s}", .{ root, i, pair[1] }), {});
                found = true;
            }
        }
        // Some local manuals are installed without rebuilding INDEX.
        if (!found and std.fs.path.basename(word).len == word.len) {
            for ("134789") |sec| {
                if (specified and !sections[sec - '0']) continue;
                const path = try std.fmt.allocPrint(a, "{s}/man/man{c}/{s}.{c}", .{ root, sec, word, sec });
                Io.Dir.cwd().access(io, path, .{}) catch continue;
                try pages.put(a, path, {});
                found = true;
            }
        }
        if (!found) std.debug.print("man: no manual page {s}\n", .{word});
    }
    std.mem.sort(Str, pages.keys(), {}, order);
    for (pages.keys()) |page| {
        if (paths) try out.print("{s}\n", .{page}) else {
            var per_page = std.heap.ArenaAllocator.init(alloc);
            defer per_page.deinit();
            const pa = per_page.allocator();
            const source = try Io.Dir.cwd().readFileAlloc(io, page, pa, .unlimited);
            const prepared = if (mode == .terminal) try @import("tbl.zig").terminalManual(pa, source) else source;
            try @import("troff.zig").formatManual(io, pa, root, prepared, out, mode, true);
        }
    }
    return @intFromBool(pages.count() == 0);
}

test "manual section order puts the base page before extensions" {
    try std.testing.expect(order({}, "9p.3", "9p-cmdbuf.3"));
    try std.testing.expect(order({}, "9p-cmdbuf.3", "9pclient.3"));
}

fn signature(line: Str, key: Str) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    while (words.next()) |entry| {
        const word = if (entry[0] == '*') entry[1..] else entry;
        if (word.len > key.len and word[key.len] == '(' and std.ascii.eqlIgnoreCase(word[0..key.len], key)) return true;
    }
    return false;
}
fn synopsis(a: Allocator, source: Str, key: Str, out: *Io.Writer) !void {
    const begin = std.mem.find(u8, source, ".SH SYNOPSIS") orelse return;
    var lines = std.mem.splitScalar(u8, source[begin..], '\n');
    _ = lines.next();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, ".SH ")) break;
        var text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        if (text[0] == '.') {
            if (!std.mem.startsWith(u8, text, ".B ")) continue;
            text = text[3..];
        }
        var words = std.mem.tokenizeAny(u8, text, " \t");
        while (words.next()) |word| {
            if (buf.items.len != 0) try buf.append(a, ' ');
            try buf.appendSlice(a, word);
        }
        if (std.mem.endsWith(u8, buf.items, ",")) continue;
        if (signature(buf.items, key)) try out.print("\t{s}\n", .{buf.items});
        buf.clearRetainingCapacity();
    }
}
fn systemMan(a: Allocator, io: Io, key: Str, out: *Io.Writer) !void {
    if (@import("builtin").os.tag == .windows) return;
    for ([_]Str{ "2", "3" }) |section| {
        const result = std.process.run(a, io, .{ .argv = &.{ "/usr/bin/man", section, key } }) catch continue;
        var end: usize = 0;
        for (result.stdout) |c| {
            if (c == 8) {
                end -|= 1;
                continue;
            }
            result.stdout[end] = c;
            end += 1;
        }
        var lines = std.mem.splitScalar(u8, result.stdout[0..end], '\n');
        var inside = false;
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "SYNOPSIS") != null) inside = true;
            if (std.mem.find(u8, line, "DESCRIPTION") != null) inside = false;
            if (!inside or !signature(line, key)) continue;
            if (line[0] == ' ' or line[0] == '+') try out.print("\t{s}\n", .{line[1..]}) else try out.print("{s}\n", .{line});
        }
    }
}

pub fn sig(io: Io, gpa: Allocator, root: ?Str, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var keys: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        var words = std.mem.tokenizeAny(u8, arg, " \n");
        while (words.next()) |word| {
            const key = try a.alloc(u8, word.len);
            var i: usize = 0;
            for (word) |c| if (std.ascii.isAlphanumeric(c) or c == '_') {
                key[i] = std.ascii.toLower(c);
                i += 1;
            };
            if (i != 0) try keys.append(a, key[0..i]);
        }
    }
    if (keys.items.len == 0) {
        std.debug.print("Usage: sig function ...\n", .{});
        return 1;
    }
    const prefix = root orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    const dir = try Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ prefix, "man", "man3" }), .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.find(u8, entry.name, ".3") != null) try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, order);
    var pages: std.ArrayList(Str) = .empty;
    for (names.items) |name| try pages.append(a, dir.readFileAlloc(io, name, a, .unlimited) catch continue);
    for (keys.items) |key| {
        for (pages.items) |page| try synopsis(a, page, key, out);
        try systemMan(a, io, key, out);
    }
    return 0;
}
