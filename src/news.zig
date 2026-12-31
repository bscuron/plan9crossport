const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const meta = @import("metadata.zig");
const Item = struct {
    name: Str,
    time: i64,
    fn newer(_: void, x: Item, y: Item) bool {
        return x.time > y.time;
    }
};
const News = struct {
    io: Io,
    a: std.mem.Allocator,
    root: Str,
    home: ?Str,
    db: Str,
    zone: ?Str,
    out: *Io.Writer,
    fn print(n: News, name: Str) !void {
        const path = try std.fs.path.join(n.a, &.{ n.root, name });
        const file = Io.Dir.cwd().openFile(n.io, path, .{}) catch |err| {
            std.debug.print("news: {s}: {s}\n", .{ path, meta.errorText(err) });
            return;
        };
        defer file.close(n.io);
        const info = try file.stat(n.io);
        const user: Str = if (meta.owner(path)) |owner| try @import("ls.zig").account(n.a, n.db, owner.uid) else "none";
        try n.out.print("\n{s} ({s}) ", .{ name, user });
        try @import("calendar.zig").writeDate(n.io, n.zone, info.mtime.toSeconds(), n.out);
        try n.out.writeByte('\n');
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(n.io, &buf);
        var lines: u8 = 2;
        while (true) {
            const c = reader.interface.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
            if (c == '\n') {
                if (lines == 2) continue;
                lines += 1;
            } else {
                if (lines != 0) try n.out.writeByte('\t');
                lines = 0;
            }
            try n.out.writeByte(c);
        }
        if (lines == 0) try n.out.writeByte('\n');
    }
    fn list(n: News, mode: u8) !u8 {
        var since: i64 = std.math.minInt(i64);
        if (n.home) |home| {
            const marker = try std.fs.path.join(n.a, &.{ home, "lib", "newstime" });
            if (Io.Dir.cwd().statFile(n.io, marker, .{})) |info| {
                since = info.mtime.toSeconds();
            } else |_| {}
            if (mode == 0) {
                if (Io.Dir.cwd().createFile(n.io, marker, .{})) |file| file.close(n.io) else |_| {}
            }
        }
        const dir = Io.Dir.cwd().openDir(n.io, n.root, .{ .iterate = true }) catch |err| {
            std.debug.print("news: {s}: {s}\n", .{ n.root, meta.errorText(err) });
            return 1;
        };
        defer dir.close(n.io);
        var entries: std.ArrayList(Item) = .empty;
        var it = dir.iterate();
        while (try it.next(n.io)) |e| {
            if (std.mem.eql(u8, e.name, "core") or std.mem.eql(u8, e.name, "dead.letter")) continue;
            const info = meta.stat(n.io, dir, e.name) catch continue;
            if (info.size == 0 or (mode != 'a' and info.mtime.toSeconds() < since)) continue;
            try entries.append(n.a, .{ .name = try n.a.dupe(u8, e.name), .time = info.mtime.toSeconds() });
        }
        std.mem.sort(Item, entries.items, {}, Item.newer);
        if (mode == 'n') {
            if (entries.items.len == 0) return 0;
            try n.out.writeAll("news:");
            for (entries.items) |entry| try n.out.print(" {s}", .{entry.name});
            try n.out.writeByte('\n');
        } else for (entries.items) |entry| try n.print(entry.name);
        return 0;
    }
};
pub fn run(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = env.get("PLAN9") orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    const n = News{ .io = io, .a = a, .root = try std.fs.path.join(a, &.{ base, "news" }), .home = env.get("HOME"), .zone = env.get("timezone"), .db = Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", a, .limited(1 << 24)) catch "", .out = out };
    var args = argv;
    if (args.len == 0) return n.list(0);
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags) |f| switch (f) {
            'a', 'n' => if (try n.list(f) != 0) return 1,
            else => {
                std.debug.print("news: bad option {c}\n", .{f});
                return 1;
            },
        };
    }
    for (args) |name| try n.print(name);
    return 0;
}
