// Page composition for the troff device stream produced by tmac.pm.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn num(s: Str) i64 {
    return std.fmt.parseInt(i32, s, 10) catch 0;
}
const Item = struct {
    kind: enum { box, space, need, brk, other, head, foot, end, group, tail } = .box,
    data: Str = "",
    x: i64 = 0,
    dy: i64 = 0,
    size: i64 = 0,
    font: i64 = 0,
    fn emit(it: Item, out: *Io.Writer, y: *i64, started: *bool) !void {
        if (it.kind == .box) {
            y.* += it.dy;
            try out.print("V{d}\n", .{y.*});
            if (started.*) try out.print("s{d}\nf{d}\n", .{ it.size, it.font });
            started.* = true;
            try out.print("H{d}\n", .{it.x});
        } else if (it.kind == .space) y.* += it.dy;
        try out.writeAll(it.data);
    }
};
const Group = struct {
    pn: i64,
    items: []const Item,
    fn emit(g: Group, out: *Io.Writer, started: *bool) !void {
        var y: i64 = 0;
        for (g.items) |it| try it.emit(out, &y, started);
    }
};
fn compose(a: Allocator, input: Str, out: *Io.Writer, minfull: i64) !u8 {
    var buf = Io.Writer.Allocating.init(a);
    var items: std.ArrayList(Item) = .empty;
    var i: usize = 0;
    while (i < input.len and input[i] == 'x' and !std.mem.startsWith(u8, input[i..], "x X ")) {
        i = if (std.mem.indexOfScalarPos(u8, input, i, '\n')) |j| j + 1 else input.len;
    }
    try out.writeAll(input[0..i]);
    var top: ?i64 = null;
    var bot: ?i64 = null;
    var phys: ?i64 = null;
    var x: i64 = 0;
    var y: i64 = 0;
    var base: i64 = 0;
    var size: i64 = 0;
    var font: i64 = 0;
    var slugs: usize = 0;
    var bytes: usize = 0;
    while (true) {
        var item = Item{ .x = x, .size = size, .font = font, .dy = y - base };
        var first_x = true;
        var first_y = true;
        slugs += 1;
        scan: while (i < input.len) {
            const start = i;
            const c = input[i];
            i += 1;
            switch (c) {
                'p', 'V', 'H', 's', 'f', 'h', 'v' => {
                    if (i < input.len and input[i] == '-') i += 1;
                    while (i < input.len and std.ascii.isDigit(input[i])) i += 1;
                    const n = num(input[start + 1 .. i]);
                    switch (c) {
                        'p' => {
                            y = 0;
                            base = 0;
                            first_y = true;
                            first_x = true;
                            item.dy = 0;
                            slugs += 1;
                            continue :scan;
                        },
                        'V' => {
                            if (first_y) {
                                item.dy = n - base;
                                base = n;
                                first_y = false;
                            } else try buf.writer.print("v{d}", .{n - y});
                            y = n;
                        },
                        'H' => {
                            if (first_x) {
                                item.x = n;
                                first_x = false;
                            } else try buf.writer.print("h{d}", .{n - x});
                            x = n;
                        },
                        'h' => x += n,
                        'v' => {
                            if (first_y) base = y;
                            first_y = false;
                            y += n;
                        },
                        's' => size = n,
                        'f' => font = n,
                        else => unreachable,
                    }
                    if (c == 'V' or c == 'H') continue;
                    try buf.writer.writeAll(input[start..i]);
                    if (c != 'h') try buf.writer.writeByte('\n');
                    continue;
                },
                'x', 'n', 'D', '#', 'C', 'N' => {
                    i = if (std.mem.indexOfScalarPos(u8, input, i, '\n')) |j| j + 1 else input.len;
                    const line = input[start..i];
                    try buf.writer.writeAll(line);
                    if (c == 'n') break :scan;
                    if (!std.mem.startsWith(u8, line, "x X ")) continue;
                    var toks = std.mem.tokenizeAny(u8, line[4..], " \t\n");
                    const k = toks.next() orelse continue;
                    const arg = toks.next() orelse "";
                    if (eq(k, "PARM")) {
                        const n = num(toks.next() orelse "");
                        if (eq(arg, "NP") and top == null) top = n;
                        if (eq(arg, "FO") and bot == null) bot = n;
                        if (eq(arg, "PL") and phys == null) phys = n;
                        slugs += 1;
                        continue;
                    }
                    item.dy = num(arg);
                    item.kind = if (eq(k, "SP")) .space else if (eq(k, "NE")) .need else if (eq(k, "CMD") and eq(arg, "BP")) .brk else if (eq(k, "PT")) .head else if (eq(k, "BT")) .foot else if (eq(k, "END")) .end else if (eq(k, "US") or eq(k, "UF")) .group else .other;
                    break :scan;
                },
                '0'...'9', 'c' => {
                    if (c != 'c' and i < input.len) {
                        i += 1;
                        x += num(input[start..i]);
                    }
                    if (i < input.len) i += 1;
                    while (i < input.len and input[i] & 0xc0 == 0x80) i += 1;
                    if (first_y) base = y;
                    first_y = false;
                },
                else => {},
            }
            try buf.writer.writeAll(input[start..i]);
        } else item.kind = .tail;
        item.data = try buf.toOwnedSlice();
        bytes += item.data.len;
        try items.append(a, item);
        if (item.kind == .tail) break;
    }
    try out.print("# {d} characters, {d} lines\n# {d} slugs\n", .{ bytes, std.mem.count(u8, input, "\n"), slugs });
    const t = top orelse 0;
    const b = bot orelse 0;
    const h = phys orelse b + t;
    if (b <= t) {
        try out.writeAll("\n#MESSAGE TO USER:  Page dimensions not declared\n");
        return 1;
    }
    try out.print("# page top {d} bot {d} size {d} physbot {d}\n", .{ t, b, b - t, h });
    var headers: std.ArrayList(Group) = .empty;
    var footers: std.ArrayList(Group) = .empty;
    var body: std.ArrayList(Item) = .empty;
    i = 0;
    while (i + 1 < items.items.len) : (i += 1) {
        const it = items.items[i];
        if (it.kind == .head or it.kind == .foot) {
            const start = i;
            while (i + 1 < items.items.len and items.items[i].kind != .end) i += 1;
            const groups = if (it.kind == .head) &headers else &footers;
            try groups.append(a, .{ .pn = it.dy, .items = items.items[start..@min(i + 1, items.items.len - 1)] });
        } else try body.append(a, it);
    }
    var started = false;
    var page: usize = 0;
    i = 0;
    while (i < body.items.len) : (page += 1) {
        const pn = if (page < headers.items.len) headers.items[page].pn else @as(i64, @intCast(page + 1));
        try out.print("p{d}\n", .{pn});
        if (page < headers.items.len) try headers.items[page].emit(out, &started) else if (page == headers.items.len) try out.print("\n#MESSAGE TO USER:  ran out of page titles at {d}\n", .{pn});
        try out.print("V{d}\n", .{t});
        var v = t;
        const start = i;
        var spaces: i64 = 0;
        while (i < body.items.len) : (i += 1) {
            const it = &body.items[i];
            if (it.kind == .brk) {
                i += 1;
                break;
            }
            var need = if (it.kind == .box or it.kind == .need) it.dy else 0;
            if (it.kind == .group) for (body.items[i + 1 ..]) |sub| {
                if (sub.kind == .end) break;
                if (sub.kind == .box or sub.kind == .space) need += sub.dy;
            };
            if (v > t and v + need > b) break;
            if (it.kind == .space) {
                if (v == t or it.dy < 0) it.dy = 0;
                if (it.dy > 0) spaces += 1;
            }
            if (it.kind == .space or it.kind == .box) v += it.dy;
        }
        var extra = if (v < b and (v - t) * 100 >= (b - t) * minfull) b - v else 0;
        v = t;
        for (body.items[start..i]) |*it| {
            if (it.kind == .space and it.dy > 0) {
                const pad = @divTrunc(extra, spaces);
                extra -= pad;
                spaces -= 1;
                it.dy += pad;
            }
            try it.emit(out, &v, &started);
        }
        if (page < footers.items.len) try footers.items[page].emit(out, &started) else if (page == footers.items.len) try out.print("\n#MESSAGE TO USER:  ran out of page bottoms at {d}\n", .{pn});
        try out.print("V{d}\n", .{h});
    }
    try out.writeAll(items.items[items.items.len - 1].data);
    return 0;
}
pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var minfull: i64 = 90;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        if (args[0][1] == 'm') minfull = std.math.clamp(num(args[0][2..]), 0, 100);
    }
    const paths: []const [:0]const u8 = if (args.len == 0) &.{"-"} else args;
    for (paths) |path| {
        const input = if (eq(path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try reader.interface.allocRemaining(a, .unlimited);
        } else try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        const rc = try compose(a, input, out, minfull);
        if (rc != 0) return rc;
    }
    return 0;
}

test "page composition and extra vertical space match auxpm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try compose(arena.allocator(), "x init\nV0\np1\nx X PARM NP 720\nx X PARM FO 7200\ns10\nf1\nH20\nV120\ncA\nn120 0\nx X SP 90\nH80\nV240\ncB\nn120 0\nx trailer\nV7920\nx stop\n", &out, 90));
    try std.testing.expectEqualStrings("x init\n# 96 characters, 19 lines\n# 7 slugs\n# page top 720 bot 7200 size 6480 physbot 7920\np1\n\n#MESSAGE TO USER:  ran out of page titles at 1\nV720\nV840\nH20\n\n\nx X PARM NP 720\nx X PARM FO 7200\ns10\n\nf1\n\n\n\ncA\nn120 0\nx X SP 90\nV1050\ns10\nf1\nH80\n\n\ncB\nn120 0\n\n#MESSAGE TO USER:  ran out of page bottoms at 1\nV7920\nx trailer\n\nx stop\n", out.buffered());
}
