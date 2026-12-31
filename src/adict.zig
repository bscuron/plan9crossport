const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const acme = @import("acme.zig");
const dict = @import("dict.zig");

const App = struct {
    io: Io,
    gpa: Alloc,
    env: *const Env,
    user: Str,
    address: Str,
    workers: Io.Group = .init,

    fn spawn(app: *App, book: Str, word: Str) !void {
        const b = try app.gpa.dupeSentinel(u8, book, 0);
        errdefer app.gpa.free(b);
        const w = try app.gpa.dupeSentinel(u8, word, 0);
        errdefer app.gpa.free(w);
        try app.workers.concurrent(app.io, worker, .{ app, b, w });
    }
    fn worker(app: *App, book: [:0]const u8, word: [:0]const u8) Io.Cancelable!void {
        defer app.gpa.free(book);
        defer app.gpa.free(word);
        app.window(book, word, "") catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("adict: {s}\n", .{@errorName(err)});
        };
    }
    fn window(app: *App, book: [:0]const u8, word: [:0]const u8, catalog: Str) anyerror!void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var win: acme.Window = undefined;
        try win.connect(app.io, app.address, app.user, null);
        defer win.close(app.io);
        try win.ctl(try std.fmt.allocPrint(a, "name /adict/{s}{s}{s}\n", .{ book, if (book.len == 0) @as(Str, "") else "/", word }));
        if (book.len == 0) {
            try win.write("body", catalog);
        } else if (word.len > 0) {
            var output = Io.Writer.Allocating.init(a);
            _ = try dict.run(app.io, app.gpa, app.env, &.{ "-d", book, "--", word }, &output.writer, false);
            if (output.written().len != 0) try win.write("body", output.written());
        }
        try win.ctl("clean\n");
        var events = try acme.Events.open(&win);
        defer events.close();
        while (try events.next()) |event| {
            const raw = event.original;
            if (raw.origin != 'M') continue;
            switch (raw.op) {
                'x', 'X' => {
                    var buf: [64]u8 = undefined;
                    try events.write(try std.fmt.bufPrint(&buf, "M{c}{d} {d}\n", .{ raw.op, raw.q0, raw.q1 }));
                },
                'l', 'L' => {
                    const target = event.expanded.text.bytes();
                    if (target.len == 0 or std.mem.indexOfAny(u8, target, "\r\n") != null) continue;
                    if (book.len == 0) try app.spawn(target, "") else try app.spawn(book, target);
                },
                else => {},
            }
        }
    }
};
fn usage() u8 {
    std.debug.print("usage: adict [-d dict] [word...]\n", .{});
    return 1;
}
pub fn run(io: Io, gpa: Alloc, user: Str, env: *const Env, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var book: [:0]const u8 = "";
    if (args.len != 0 and std.mem.startsWith(u8, args[0], "-d")) {
        if (args[0].len > 2) {
            book = args[0][2..];
            args = args[1..];
        } else {
            if (args.len < 2) return usage();
            book = args[1];
            args = args[2..];
        }
    }
    if (args.len != 0 and std.mem.startsWith(u8, args[0], "-")) return usage();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var catalog: Str = "";
    if (book.len == 0) {
        var list = Io.Writer.Allocating.init(a);
        _ = try dict.run(io, gpa, env, &.{ "-d", "?" }, &list.writer, false);
        catalog = list.written();
        if (std.mem.indexOfScalar(u8, catalog, '\n')) |i| catalog = catalog[i + 1 ..];
        if (args.len != 0) {
            var lines = std.mem.splitScalar(u8, catalog, '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "   ") or line.len < 4 or line[3] == '[') continue;
                book = try a.dupeSentinel(u8, line[3 .. std.mem.indexOfScalar(u8, line, '\t') orelse line.len], 0);
                break;
            }
            if (book.len == 0) {
                std.debug.print("no dictionaries present on this system\n", .{});
                return 1;
            }
        }
    }
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    var app = App{ .io = io, .gpa = gpa, .env = env, .user = user, .address = try std.fmt.allocPrint(a, "unix!{s}/acme", .{ns}) };
    defer app.workers.cancel(io);
    if (args.len == 0) try app.window(book, "", catalog) else for (args) |word| try app.window(book, word, catalog);
    try app.workers.await(io);
    return 0;
}
