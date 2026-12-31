// Repeatable Venti data-block write and readback workload.
const std = @import("std");
const vt = @import("venti.zig");
const units = @import("ventiarena.zig").units;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;

// randtest uses the Mitchell-Reeds sequence regardless of host libc.
// Only the first four bytes of this template change between blocks.
fn fillTemplate(buf: []u8, seed: i64, percent: u32) void {
    var state: [607]u32 = undefined;
    var x: u64 = @intCast(@mod(seed, 2147483647));
    if (x == 0) x = 89482311;
    for (0..state.len + 20) |i| {
        x = (x * 48271) % 2147483647;
        if (i >= 20) state[i - 20] = @intCast(x);
    }
    const max = @max(1, percent * 256 / 100);
    var tap: usize = 0;
    var feed: usize = state.len - 273;
    for (buf) |*byte| {
        tap = if (tap == 0) state.len - 1 else tap - 1;
        feed = if (feed == 0) state.len - 1 else feed - 1;
        state[feed] = (state[feed] + state[tap]) & 0x7fffffff;
        byte.* = @intCast(state[feed] % max);
    }
}

const Work = struct {
    data: Str,
    count: usize,
    order: ?[]u32,
    workers: usize,
    verbose: bool,

    fn transfer(w: Work, a: Alloc, c: *vt.Client, index: usize, write: bool) anyerror!void {
        const block = try a.dupe(u8, w.data);
        defer a.free(block);
        const reply = try a.alloc(u8, if (write) 0 else block.len);
        defer a.free(reply);
        var i = index;
        while (i < w.count) : (i += w.workers) {
            const number: u32 = if (w.order) |order| order[i] else @intCast(i);
            std.mem.writeInt(u32, block[0..4], number, .little);
            if (write) {
                _ = try c.write(vt.data_type, block);
            } else {
                const raw = try c.read(vt.score(block), vt.data_type, reply);
                if (!std.mem.eql(u8, block, raw)) return error.IncorrectData;
            }
            if (w.verbose) std.debug.print("{s} block {d} ({d} bytes)\n", .{ if (write) @as(Str, "write") else "read", number, block.len });
        }
    }

    fn phase(w: Work, io: Io, a: Alloc, sessions: []vt.Session, write: bool, out: *Io.Writer) !void {
        const tasks = try a.alloc(Io.Future(anyerror!void), sessions.len - 1);
        defer a.free(tasks);
        var active: usize = 0;
        defer for (tasks[0..active]) |*task| task.cancel(io) catch {};
        const start = Io.Timestamp.now(io, .awake);
        for (sessions[1..], tasks, 1..) |*s, *task, i| {
            task.* = try io.concurrent(transfer, .{ w, a, &s.client, i, write });
            active += 1;
        }
        try w.transfer(a, &sessions[0].client, 0, write);
        while (active != 0) {
            active -= 1;
            try tasks[active].await(io);
        }
        const ns = start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds();
        const seconds = @as(f64, @floatFromInt(@max(1, ns))) / 1e9;
        const bytes = @as(u64, w.count) * w.data.len;
        try out.print("{s}: {d} bytes / {d:.3} seconds = {d:.6} MB/s\n", .{ if (write) @as(Str, "write") else "read", bytes, seconds, @as(f64, @floatFromInt(bytes)) / 1e6 / seconds });
        try out.flush();
    }
};

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var size: u64 = 8192;
    var seed: i64 = 0;
    var percent: u32 = 50;
    var host = env.get("venti");
    var read = false;
    var write = false;
    var permute = false;
    var verbose = false;
    var total: u64 = 1024 * 1024 * 1024;
    var limit: u64 = 0;
    var workers: usize = 0;
    while (args.len != 0) {
        const arg = args[0];
        args = args[1..];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'r' => read = true,
            'w' => write = true,
            'P' => permute = true,
            'V' => verbose = true,
            'h', 'b', 'n', 'M', 'm', 's', 'p' => {
                const val = try @import("services.zig").value(arg[end..], &args);
                switch (flag) {
                    'h' => host = val,
                    'b' => size = try units(val),
                    'n' => total = try units(val),
                    'M' => limit = try units(val),
                    'm' => workers = try std.fmt.parseInt(usize, val, 10),
                    's' => seed = try std.fmt.parseInt(i64, val, 10),
                    else => percent = try std.fmt.parseInt(u32, val, 10),
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (size < 4 or size > 65535 or percent > 100 or workers > 64) return error.Usage;
    const count = std.math.cast(u32, @min(total / size, if (limit == 0) std.math.maxInt(u64) else limit)) orelse return error.TooManyBlocks;
    workers = @max(1, @min(workers, count));
    const data = try a.alloc(u8, @intCast(size));
    defer a.free(data);
    fillTemplate(data, seed, percent);
    const order = if (permute) try a.alloc(u32, count) else null;
    defer if (order) |ids| a.free(ids);
    const sessions = try a.alloc(vt.Session, workers);
    defer a.free(sessions);
    var connected: usize = 0;
    defer for (sessions[0..connected]) |*s| s.close(io);
    for (sessions) |*s| {
        try s.connect(io, host orelse return error.NoVentiAddress);
        connected += 1;
    }
    const work = Work{ .data = data, .count = count, .order = order, .workers = workers, .verbose = verbose };
    var prng = std.Random.DefaultPrng.init(1);
    for ([_]bool{ true, false }) |writing| {
        if ((read or write) and !(if (writing) write else read)) continue;
        if (order) |ids| {
            for (ids, 0..) |*id, i| id.* = @intCast(i);
            prng.random().shuffleWithIndex(u32, ids, u32);
        }
        try work.phase(io, a, sessions, writing, out);
    }
    return 0;
}

test "Venti randtest uses the same default block template as Plan 9" {
    var data: [16]u8 = undefined;
    fillTemplate(&data, 0, 50);
    try std.testing.expectEqualSlices(u8, &.{ 107, 31, 15, 107, 35, 52, 85, 105, 42, 113, 40, 62, 54, 72, 35, 99 }, &data);
    fillTemplate(&data, -1, 0);
    try std.testing.expect(std.mem.allEqual(u8, &data, 0));
}
