const std = @import("std");
const X = @import("xclient.zig");
const Window = @import("xwindow.zig");
const Str = []const u8;
const monitors = @import("riomonitors.zig");
const Pair = [2]i32;
fn number(s: Str) !i32 {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return error.BadSyntax;
    const hex = std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X");
    const digits = if (hex) s[2..] else s;
    for (digits) |c| if (!std.ascii.isHex(c)) return error.BadSyntax;
    return std.fmt.parseInt(i32, digits, if (hex) 16 else if (s[0] == '0') 8 else 10) catch return error.BadSyntax;
}
fn pair(s: Str) !Pair {
    const i = std.mem.indexOfAny(u8, s, ", ") orelse return error.BadSyntax;
    return .{ try number(s[0..i]), try number(s[i + 1 ..]) };
}
pub fn geometry(original: Str, old: X.Rect) !X.Rect {
    return parseGeometry(original, old);
}

// devdraw/winsize.c accepts the absolute geometry forms shared with
// xshove, but requires a size and never interprets relative changes.
pub fn windowSize(s: Str) !X.Rect {
    return parseGeometry(s, null);
}
fn parseGeometry(original: Str, previous: ?X.Rect) !X.Rect {
    var s = original;
    const delta: i32 = if (s.len == 0) return error.BadSyntax else switch (s[0]) {
        '-' => -1,
        '+' => 1,
        else => 0,
    };
    if (delta != 0) {
        if (previous == null) return error.BadSyntax;
        s = s[1..];
    }
    var pos: ?Pair = null;
    var size: ?Pair = null;
    // strtol(..., 0) consumes the hexadecimal prefix before looking
    // for the 'x' that separates the two dimensions.
    var dim_end: usize = 0;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        dim_end = 2;
        while (dim_end < s.len and std.ascii.isHex(s[dim_end])) dim_end += 1;
    } else while (dim_end < s.len and std.ascii.isDigit(s[dim_end])) dim_end += 1;
    if (dim_end < s.len and s[dim_end] == 'x') {
        const i = dim_end;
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
    if (previous == null and size == null) return error.BadSyntax;
    const old = previous orelse std.mem.zeroes(X.Rect);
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
    // Unqualified Windows coordinates span the desktop. With -s, use the
    // chosen screen's origin for both listings and absolute positioning.
    const screens: []const monitors.Rect = if (native and argv.len != args.len) blk: {
        const survey = try @import("winmonitors.zig").Survey.read(arena.allocator(), false);
        if (screen >= survey.areas.items.len) return error.NoScreen;
        break :blk survey.areas.items;
    } else &.{};
    var w: if (native) void else Window = undefined;
    if (!native) try w.openScreen(io, a, env, screen);
    defer if (!native) w.close();
    const q = if (native) @import("winclients.zig").Query{ .a = arena.allocator() } else X.Query{ .w = &w, .a = arena.allocator() };
    if (argv.len == 2) _ = try geometry(argv[1], std.mem.zeroes(X.Rect));
    for (try q.list(0)) |client| {
        const r = localRect(client.rect, screens, screen) orelse continue;
        var buf: [64]u8 = undefined;
        if (argv.len == 0) {
            const rect = try std.fmt.bufPrint(&buf, "{d},{d},{d},{d}", .{ r.x, r.y, r.x + r.width, r.y + r.height });
            try out.print("{x:0>8} {s:<20} {s:<10} {s}\n", .{ client.id, rect, client.instance orelse "<nil>", client.class orelse "<nil>" });
        } else {
            const id = try std.fmt.bufPrint(&buf, "{x:0>8}", .{client.id});
            for ([_]?Str{ client.instance, client.class, id }) |field| {
                if (std.mem.indexOf(u8, field orelse continue, argv[0]) != null) {
                    var target = try geometry(argv[1], r);
                    if (screens.len != 0) {
                        target.x +|= screens[screen].left;
                        target.y +|= screens[screen].top;
                    }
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
    try std.testing.expectEqual(old, try geometry("062x036@012,024", std.mem.zeroes(X.Rect)));
    try std.testing.expectEqual(old, try geometry("0x32x0X1e@0xa,0x14", std.mem.zeroes(X.Rect)));
    try std.testing.expectError(error.BadSyntax, geometry("08,09", old));
    try std.testing.expectEqual(15, (try geometry("-1,5", old)).y);
    try std.testing.expectEqual(53, (try geometry("+3x2", old)).width);
    try std.testing.expectError(error.BadSyntax, geometry("10,20 30,40", old));
}

fn localRect(r: X.Rect, screens: []const monitors.Rect, screen: usize) ?X.Rect {
    if (screens.len == 0) return r;
    const index = monitors.nearest(screens, .{ .left = r.x, .top = r.y, .right = r.x +| r.width, .bottom = r.y +| r.height });
    if (index != screen) return null;
    return .{ .x = r.x - screens[index].left, .y = r.y - screens[index].top, .width = r.width, .height = r.height };
}

test "xshove screen selection uses monitor-local coordinates for Windows" {
    const screens = [_]monitors.Rect{
        .{ .left = 0, .top = 0, .right = 1920, .bottom = 1080 },
        .{ .left = -1200, .top = -300, .right = 0, .bottom = 900 },
    };
    const r = X.Rect{ .x = -1180, .y = -250, .width = 450, .height = 700 };
    try std.testing.expectEqual(r, localRect(r, &.{}, 0).?);
    try std.testing.expect(localRect(r, &screens, 0) == null);
    try std.testing.expectEqual(X.Rect{ .x = 20, .y = 50, .width = 450, .height = 700 }, localRect(r, &screens, 1).?);
}
