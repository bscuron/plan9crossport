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
        if (!found) std.debug.print("man: no manual page {s}\n", .{word});
    }
    std.mem.sort(Str, pages.keys(), {}, order);
    for (pages.keys()) |page| {
        if (paths) try out.print("{s}\n", .{page}) else {
            var per_page = std.heap.ArenaAllocator.init(alloc);
            defer per_page.deinit();
            const pa = per_page.allocator();
            const source = try Io.Dir.cwd().readFileAlloc(io, page, pa, .unlimited);
            try @import("troff.zig").formatManual(io, pa, root, source, out, mode, true);
        }
    }
    return @intFromBool(pages.count() == 0);
}

test "manual section order puts the base page before extensions" {
    try std.testing.expect(order({}, "9p.3", "9p-cmdbuf.3"));
    try std.testing.expect(order({}, "9p-cmdbuf.3", "9pclient.3"));
}
