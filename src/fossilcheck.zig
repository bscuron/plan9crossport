// Non-mutating Fossil epoch, block graph and active directory checks.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const fs = @import("fossil.zig");
const vt = @import("venti.zig");
const disk = @import("diskfs.zig");

fn percent(val: u32, total: u32) f64 {
    return @as(f64, @floatFromInt(val)) * 100 / @as(f64, @floatFromInt(total));
}
const Checker = struct {
    a: Alloc,
    out: *Io.Writer,
    r: fs.Reader,
    seen: []u8,
    epoch: u32,
    visited: u32 = 0,
    verbose: bool,

    fn walk(c: *Checker, link: vt.Score, kind: u8, tag: u32, parent: fs.Label, depth: u16) anyerror!void {
        if (depth > 512) return error.TooDeep;
        const im = &c.r.image;
        const addr = fs.local(link) orelse {
            if (c.r.client == null or std.mem.eql(u8, &link, &vt.empty)) return;
            const raw = try c.a.alloc(u8, im.header.block_size);
            defer c.a.free(raw);
            return c.r.block(link, kind, tag, raw);
        };
        const label = try im.label(addr);
        if (label.kind != kind or label.tag != tag or label.state == 0 or label.state == fs.Label.bad) return error.BadLabel;
        if (parent.epoch < label.epoch or parent.epoch >= label.close) return error.BadEpoch;
        const mark = &c.seen[addr];
        if (parent.epoch == c.epoch and label.epoch == c.epoch) {
            if (mark.* & 2 != 0) return error.EpochJoin;
            mark.* |= 2;
        }
        if (parent.state & fs.Label.copied == 0 and parent.epoch == label.epoch) {
            if (mark.* & 4 != 0) return error.CopyJoin;
            mark.* |= 4;
        }
        if (c.epoch == im.super.high) {
            if (mark.* & 1 != 0) return error.ActiveJoin;
            if (label.state & fs.Label.closed != 0) return error.ClosedBlock;
        }
        if (mark.* & 1 != 0) return;
        mark.* |= 1;
        const count = im.header.count();
        const progress = c.visited % @max(count / 100, 1) == 0;
        c.visited += 1;
        if (progress) try c.out.print("check: visited {d}/{d} blocks ({d:.0}%)\n", .{ c.visited, count, percent(c.visited, count) });
        const data = try c.a.alloc(u8, im.header.block_size);
        defer c.a.free(data);
        try im.read(addr, data);
        switch (kind) {
            vt.data_type => {},
            vt.dir_type => {
                for (0..data.len / 40) |i| {
                    const raw = data[i * 40 ..][0..40];
                    if (raw[8] & vt.Entry.active == 0) continue;
                    const e = try fs.Entry.unpack(raw);
                    if (e.snap != 0) {
                        if (e.snap >= c.epoch) return error.BadSnapshot;
                        continue;
                    }
                    if (e.file.flags & vt.Entry.local != 0 and e.tag < 32) return error.BadTag;
                    try c.walk(e.file.link, e.file.kind, e.tag, label, depth + 1);
                }
            },
            else => for (0..data.len / 20) |i| try c.walk(data[i * 20 ..][0..20].*, kind - 1, tag, label, depth + 1),
        }
    }

    fn epochs(c: *Checker) !void {
        const im = &c.r.image;
        const count = im.header.count();
        var roots: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer roots.deinit(c.a);
        for (0..count) |addr| {
            const l = try im.label(@intCast(addr));
            if (l.state != 0 and l.tag == 1 and l.epoch >= im.super.low and l.epoch <= im.super.high)
                try roots.put(c.a, l.epoch, @intCast(addr));
        }
        while (c.epoch >= im.super.low) : (c.epoch -= 1) {
            try c.out.print("checking epoch {d}...\n", .{c.epoch});
            const addr = roots.get(c.epoch) orelse return error.MissingRoot;
            if (c.epoch == im.super.high and addr != im.super.active) return error.BadRoot;
            const l = try im.label(addr);
            if (l.kind != vt.dir_type) return error.BadRoot;
            for (c.seen) |*mark| mark.* &= 1;
            c.seen[addr] = 7;
            var raw: [40]u8 = undefined;
            try im.read(addr, &raw);
            const root = try fs.Entry.unpack(&raw);
            if (root.file.kind != vt.dir_type or root.file.flags & vt.Entry.active == 0) return error.BadRoot;
            try c.walk(root.file.link, vt.dir_type, root.tag, l, 0);
        }
    }

    fn report(c: *Checker) !void {
        const im = &c.r.image;
        var free: u32 = 0;
        var lost: u32 = 0;
        for (c.seen, 0..) |mark, addr| {
            if (mark & 1 != 0) continue;
            const l = try im.label(@intCast(addr));
            if (l.isoReserved()) continue;
            if (l.state == 0 or l.close <= im.super.low or l.close == l.epoch) {
                free += 1;
            } else if (l.state & fs.Label.closed == 0) {
                lost += 1;
                try c.out.print("# bclose 0x{x} 0\n", .{addr});
            }
        }
        const total = im.header.count();
        const used = total - free - lost;
        try c.out.print("fsys blocks: total={d} used={d}({d:.1}%) free={d}({d:.1}%) lost={d}({d:.1}%)\n", .{ total, used, percent(used, total), free, percent(free, total), lost, percent(lost, total) });
    }
    fn visit(c: *Checker, pair: fs.Pair, prefix: Str, depth: u16) anyerror!void {
        if (depth > 256) return error.DirectoryTooDeep;
        var it = try fs.Iterator.init(c.a, &c.r, pair);
        defer it.deinit();
        while (try it.next()) |item| {
            if (item.children) |children| {
                const path = try std.fmt.allocPrint(c.a, "{s}/{s}", .{ prefix, item.dir.name });
                defer c.a.free(path);
                if (c.verbose) try c.out.print("{s}/\n", .{path});
                if (item.dir.mode & fs.snapshot_bit == 0) try c.visit(children, path, depth + 1);
            }
        }
    }
};

/// Mark active blocks with 1 and closed historical blocks with 2.
/// Reject shared or archived epochs that cannot be reclaimed this way.
pub fn owned(a: Alloc, r: fs.Reader) ![]u8 {
    const im = &r.image;
    if (im.super.current != fs.nil or im.super.next != fs.nil) return error.EpochHistory;
    const seen = try a.alloc(u8, im.header.count());
    errdefer a.free(seen);
    @memset(seen, 0);
    var buf: [512]u8 = undefined;
    var sink = Io.Writer.Discarding.init(&buf);
    var checker = Checker{ .a = a, .out = &sink.writer, .r = r, .epoch = im.super.high, .verbose = false, .seen = seen };
    try checker.epochs();
    for (seen, 0..) |*mark, i| {
        const label = try im.label(@intCast(i));
        if (label.state == 0 and mark.* == 0) continue;
        if (mark.* == 0 and label.isoReserved()) {
            mark.* = 2;
            continue;
        }
        if (mark.* == 0) return error.UnsupportedLabel;
        if (label.epoch == im.super.high and label.state == fs.Label.allocated) mark.* = 1 else if (label.epoch < im.super.high and label.state == fs.Label.allocated | fs.Label.closed and label.close == label.epoch + 1) mark.* = 2 else return error.UnsupportedLabel;
    }
    return seen;
}

pub fn check(a: Alloc, r: fs.Reader, verbose: bool, out: *Io.Writer) !void {
    const seen = try a.alloc(u8, r.image.header.count());
    defer a.free(seen);
    @memset(seen, 0);
    var checker = Checker{ .a = a, .out = out, .r = r, .epoch = r.image.super.high, .verbose = verbose, .seen = seen };
    try checker.epochs();
    try checker.report();
    const buf = try a.alloc(u8, r.image.header.block_size);
    defer a.free(buf);
    try checker.visit(try r.root(buf), "", 0);
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !void {
    var args = argv;
    var verbose = false;
    var skip = false;
    var blocks: usize = 1000;
    var host = env.get("venti");
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'f' => skip = true,
            'v' => verbose = true,
            'c', 'h' => {
                const v = try @import("services.zig").value(arg[end..], &args);
                if (flag == 'h') host = v else blocks = try std.fmt.parseInt(usize, v, 10);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 1 or blocks == 0) return error.Usage;
    const d = try disk.Disk.open(io, .cwd(), args[0]);
    defer d.close();
    var image = try fs.Image.open(d);
    var cache = try disk.Cache.init(a, d, image.header.block_size, @min(blocks, image.header.end));
    defer cache.deinit();
    image.disk = cache.disk();
    var session: vt.Session = undefined;
    const online = !skip and host != null;
    if (online) try session.connect(io, host.?);
    defer if (online) session.close(io);
    try check(a, .{ .image = image, .client = if (online) &session.client else null }, verbose, out);
}

test "Fossil checker identifies reachable and unreferenced local blocks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(t.io, "fs", .{ .read = true });
    defer f.close(t.io);
    try f.setLength(t.io, 8 * 1024 * 1024);
    try fs.format(t.io, t.allocator, f, 8192, "test", false);
    const d = try disk.Disk.open(t.io, tmp.dir, "fs");
    defer d.close();
    const r = fs.Reader{ .image = try fs.Image.open(d) };
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try check(t.allocator, r, true, &out);
    try t.expectEqualStrings("checking epoch 1...\ncheck: visited 1/1003 blocks (0%)\nfsys blocks: total=1003 used=5(0.5%) free=998(99.5%) lost=0(0.0%)\n/snapshot/\n/archive/\n/active/\n", out.buffered());
    const extra = fs.Label{ .kind = 0, .tag = 33 };
    try f.writePositionalAll(t.io, &extra.pack(), try r.image.header.labelOffset(5));
    out.end = 0;
    try check(t.allocator, r, false, &out);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "# bclose 0x5 0") != null);
}
