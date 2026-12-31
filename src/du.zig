const std = @import("std");
const Io = std.Io;
const meta = @import("metadata.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

fn blockSize(arg: Str) i64 {
    const parsed = @import("strtol.zig").number(arg, false);
    var n: i64 = if (parsed.rest.len == arg.len) 1 else @bitCast(parsed.value);
    if (std.mem.startsWith(u8, parsed.rest, "k")) n *%= 1024;
    // Keep a zero block size from reaching integer division.
    return if (n == 0) 1 else n;
}

const Walk = struct {
    io: Io,
    alloc: std.mem.Allocator,
    out: *Io.Writer,
    seen: std.AutoHashMapUnmanaged(meta.Identity, void) = .empty,
    all: bool = false,
    summary: bool = false,
    quiet: bool = false,
    bytes: bool = false,
    time: bool = false,
    access: bool = false,
    qid: bool = false,
    block: i64 = 1024,

    fn size(w: *Walk, n: u64) u64 {
        if (w.bytes) return n;
        const length: i64 = @bitCast(n);
        const rounded = length +% w.block -% 1;
        const blocks: i64 = @truncate(@divTrunc(@as(i128, rounded), w.block));
        return @bitCast(@divTrunc(blocks *% w.block, 1024));
    }

    fn value(w: *Walk, info: Io.File.Stat, total: u64, nested: bool) u64 {
        // With -tq the caller overrides nested times with qids, but
        // the time returned for the operand is printed unchanged.
        if (w.time and !(nested and w.qid)) return meta.seconds(info, w.access);
        if (w.qid) return @as(@Int(.unsigned, @bitSizeOf(Io.File.INode)), @bitCast(info.inode));
        return total;
    }

    fn report(w: *Walk, path: Str, n: u64) !void {
        if (w.qid) try w.out.print("{x:0>16}\t{s}\n", .{ n, path }) else try w.out.print("{d}\t{s}\n", .{ n, path });
    }

    fn warn(w: *Walk, path: Str, err: anyerror) u64 {
        if (!w.quiet) std.debug.print("du: {s}: {s}\n", .{ path, meta.errorText(err) });
        return 0;
    }

    fn visit(w: *Walk, path: Str, info: Io.File.Stat, nested: bool) !?u64 {
        if (info.kind != .directory) {
            // The original opens each operand, but only stats its children.
            // Check access without blocking on FIFOs or opening devices.
            Io.Dir.cwd().access(w.io, path, .{ .read = true }) catch |err| return w.warn(path, err);
            return w.value(info, w.size(info.size), nested);
        }
        const dir = Io.Dir.cwd().openDir(w.io, path, .{ .iterate = true }) catch |err| return w.warn(path, err);
        defer dir.close(w.io);
        if (nested) {
            const id = meta.Identity.init(dir.handle, info.inode);
            if ((try w.seen.getOrPut(w.alloc, id)).found_existing) return null;
        }
        var it = dir.iterate();
        var total: u64 = 0;
        while (true) {
            const entry = (it.next(w.io) catch |err| {
                _ = w.warn(path, err);
                break;
            }) orelse break;
            const child = meta.stat(w.io, dir, entry.name) catch continue;
            const is_dir = child.kind == .directory;
            if (!is_dir) total +%= w.size(child.size);
            if (!is_dir and !w.all) continue;
            const name = try std.fmt.allocPrint(w.alloc, "{s}/{s}", .{ path, entry.name });
            defer w.alloc.free(name);
            var n: u64 = 0;
            if (is_dir) {
                n = try w.visit(name, child, true) orelse continue;
                total +%= n;
                if (w.summary) continue;
            } else n = w.size(child.size);
            try w.report(name, w.value(child, n, true));
        }
        return w.value(info, total, nested);
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    var w: Walk = .{ .io = io, .alloc = alloc, .out = out };
    defer w.seen.deinit(alloc);
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'a' => w.all = true,
            'f' => w.quiet = true,
            'n' => {
                w.bytes = true;
                w.all = true;
            },
            's' => w.summary = true,
            'q' => w.qid = true,
            'u' => w.access = true,
            't' => w.time = true,
            'b' => {
                if (next < arg.len) w.block = blockSize(arg[next..]) else if (args.len != 0) {
                    w.block = blockSize(args[0]);
                    args = args[1..];
                }
                break;
            },
            else => {},
        };
    }
    if (args.len == 0) args = &.{"."};
    for (args) |path| {
        const total = if (meta.stat(io, .cwd(), path)) |info| try w.visit(path, info, false) orelse unreachable else |err| w.warn(path, meta.pathError(io, path, err));
        try w.report(path, total);
    }
    return 0;
}

test "du rounds each file to blocks before converting to KiB" {
    try std.testing.expectEqual(2048, blockSize("0x2k"));
    try std.testing.expectEqual(512, blockSize("01000"));
    try std.testing.expectEqual(-2048, blockSize("-2k"));
    try std.testing.expectEqual(1, blockSize("+k"));
    try std.testing.expectEqual(1, blockSize("  k"));
    try std.testing.expectEqual(1024, blockSize("k"));
    var w: Walk = .{ .io = std.testing.io, .alloc = std.testing.allocator, .out = undefined, .block = 512 };
    try std.testing.expectEqual(0, w.size(1));
    try std.testing.expectEqual(1, w.size(513));
}
