const std = @import("std");
const X = @import("xclient.zig");
const Window = @import("xwindow.zig");
const Str = []const u8;
const Pair = [2]i32;
fn number(s: Str) !i32 {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return error.BadSyntax;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.BadSyntax;
    return std.fmt.parseInt(i32, s, 10) catch return error.BadSyntax;
}
fn pair(s: Str) !Pair {
    const i = std.mem.indexOfAny(u8, s, ", ") orelse return error.BadSyntax;
    return .{ try number(s[0..i]), try number(s[i + 1 ..]) };
}
pub fn geometry(original: Str, old: X.Rect) !X.Rect {
    var s = original;
    const delta: i32 = if (s.len == 0) return error.BadSyntax else switch (s[0]) {
        '-' => -1,
        '+' => 1,
        else => 0,
    };
    if (delta != 0) s = s[1..];
    var pos: ?Pair = null;
    var size: ?Pair = null;
    if (std.mem.indexOfScalar(u8, s, 'x')) |i| {
        const j = std.mem.indexOfScalarPos(u8, s, i + 1, '@') orelse s.len;
        size = .{ try number(s[0..i]), try number(s[i + 1 .. j]) };
        if (j < s.len) pos = try pair(s[j + 1 ..]);
    } else {
        const i = std.mem.indexOfAny(u8, s, ", ") orelse return error.BadSyntax;
        const j = std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse s.len;
        pos = try pair(s[0..j]);
        if (j < s.len) {
            const rest = s[j + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, s[i]) == null) return error.BadSyntax;
            const end = try pair(rest);
            size = .{ end[0] - pos.?[0], end[1] - pos.?[1] };
        }
    }
    var result = old;
    if (pos) |v| {
        result.x = if (delta == 0) v[0] else old.x +| delta * v[0];
        result.y = if (delta == 0) v[1] else old.y +| delta * v[1];
    }
    if (size) |v| {
        result.width = if (delta == 0) v[0] else old.width +| delta * v[0];
        result.height = if (delta == 0) v[1] else old.height +| delta * v[1];
    }
    return result;
}
pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *std.Io.Writer) !u8 {
    const native = @import("builtin").os.tag == .windows;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var screen: u8 = 0;
    var argv = args;
    if (argv.len > 0 and std.mem.startsWith(u8, argv[0], "-s")) {
        if (argv[0].len == 2) {
            argv = argv[1..];
            if (argv.len == 0) return error.Usage;
            screen = try std.fmt.parseInt(u8, argv[0], 10);
        } else screen = try std.fmt.parseInt(u8, argv[0][2..], 10);
        argv = argv[1..];
    }
    if (argv.len != 0 and argv.len != 2) return error.Usage;
    if (native and screen != 0) return error.NoScreen;
    var w: if (native) void else Window = undefined;
    if (!native) try w.openScreen(io, a, env, screen);
    defer if (!native) w.close();
    const q = if (native) @import("winclients.zig").Query{ .a = arena.allocator() } else X.Query{ .w = &w, .a = arena.allocator() };
    if (argv.len == 2) _ = try geometry(argv[1], std.mem.zeroes(X.Rect));
    for (try q.list(0)) |client| {
        const r = client.rect;
        var buf: [64]u8 = undefined;
        if (argv.len == 0) {
            const rect = try std.fmt.bufPrint(&buf, "{d},{d},{d},{d}", .{ r.x, r.y, r.x + r.width, r.y + r.height });
            try out.print("{x:0>8} {s:<20} {s:<10} {s}\n", .{ client.id, rect, client.instance orelse "<nil>", client.class orelse "<nil>" });
        } else {
            const id = try std.fmt.bufPrint(&buf, "{x:0>8}", .{client.id});
            for ([_]?Str{ client.instance, client.class, id }) |field| {
                if (std.mem.indexOf(u8, field orelse continue, argv[0]) != null) {
                    const target = try geometry(argv[1], r);
                    if (native) try client.configure(target) else try target.configure(&w, client.id);
                    break;
                }
            }
        }
    }
    if (!native and argv.len == 2) try q.sync();
    return 0;
}
test "absolute and relative sizes, positions and corners" {
    const old = X.Rect{ .x = 10, .y = 20, .width = 50, .height = 30 };
    try std.testing.expectEqual(old, try geometry("50x30@10,20", std.mem.zeroes(X.Rect)));
    try std.testing.expectEqual(old, try geometry("10 20 60 50", std.mem.zeroes(X.Rect)));
    try std.testing.expectEqual(15, (try geometry("-1,5", old)).y);
    try std.testing.expectEqual(53, (try geometry("+3x2", old)).width);
    try std.testing.expectError(error.BadSyntax, geometry("10,20 30,40", old));
}
