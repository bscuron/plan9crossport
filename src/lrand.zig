// Mitchell-Reeds generator used by lib9's srand and lrand.
const std = @import("std");
const Generator = @This();
const mask = 0x7fffffff;

state: [607]u32 = undefined,
tap: usize = 0,
feed: usize = 607 - 273,

pub fn init(seed: i64) Generator {
    var g = Generator{};
    var x: u64 = @intCast(@mod(seed, mask));
    if (x == 0) x = 89482311;
    for (0..g.state.len + 20) |i| {
        x = (x * 48271) % mask;
        if (i >= 20) g.state[i - 20] = @intCast(x);
    }
    return g;
}

pub fn next(g: *Generator) u32 {
    g.tap = if (g.tap == 0) g.state.len - 1 else g.tap - 1;
    g.feed = if (g.feed == 0) g.state.len - 1 else g.feed - 1;
    g.state[g.feed] = (g.state[g.feed] + g.state[g.tap]) & mask;
    return g.state[g.feed];
}

// lib9 shares one stream across all callers. Lock one seed or one draw
// at a time, including each individual lrand call made by frand and nrand.
var lock: std.atomic.Mutex = .unlocked;
var shared: ?Generator = null;

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

pub fn p9srand(seed: c_long) void {
    acquire();
    defer lock.unlock();
    shared = init(seed);
}

pub fn p9lrand() c_long {
    acquire();
    defer lock.unlock();
    if (shared == null) shared = init(1);
    return @intCast(shared.?.next());
}

pub fn p9rand() c_int {
    return @intCast(p9lrand() & 0x7fff);
}

/// Negative bounds pass through without consuming the stream. C divides
/// by zero for 0 and cannot finish the rejection loop above its 31-bit mask.
pub fn p9lnrand(n: c_long) error{InvalidBound}!c_long {
    if (n < 0) return n;
    if (n == 0 or n > mask) return error.InvalidBound;
    const slop = @rem(mask, n);
    while (true) {
        const v = p9lrand();
        if (v > slop) return @rem(v, n);
    }
}

pub fn p9nrand(n: c_int) error{InvalidBound}!c_int {
    return @intCast(try p9lnrand(n));
}

pub fn p9frand() f64 {
    const norm = 1.0 / (1.0 + mask);
    while (true) {
        const lo: f64 = @floatFromInt(p9lrand());
        const hi: f64 = @floatFromInt(p9lrand());
        const x = (lo * norm + hi) * norm;
        if (x < 1) return x;
    }
}

/// Read a native unsigned long from the operating system entropy source.
pub fn truerand(io: std.Io) !c_ulong {
    var value: c_ulong = undefined;
    try io.randomSecure(std.mem.asBytes(&value));
    return value;
}

test "mixed lib9 draws follow the shared sequence across a full generator cycle" {
    const t = std.testing;
    // Captured from lib9 with the same interleaving, including bounds
    // chosen to exercise rejection and both zero and negative seeds.
    const Case = struct { seed: c_long, long: c_long, short: c_int, bounded: c_int, wide: c_long, bits: u64, last: c_long };
    const cases = [_]Case{
        .{ .seed = 1, .long = 1276109474, .short = 7414, .bounded = 334338924, .wide = 4696947, .bits = 0x3fdf1d2e0b1e39f4, .last = 1495442117 },
        .{ .seed = 0, .long = 971276267, .short = 15519, .bounded = 301437071, .wide = 92377967, .bits = 0x3fc20ded349ff395, .last = 676325841 },
        .{ .seed = -1, .long = 871374172, .short = 25352, .bounded = 566627338, .wide = 3471603, .bits = 0x3fe80457de75e8df, .last = 1773556939 },
    };
    try t.expectEqual(cases[0].long, p9lrand());
    for (cases) |c| {
        p9srand(c.seed);
        try t.expectEqual(-7, try p9nrand(-7));
        try t.expectError(error.InvalidBound, p9nrand(0));
        if (@bitSizeOf(c_long) > 32) try t.expectError(error.InvalidBound, p9lnrand(mask + 1));
        try t.expectEqual(c.long, p9lrand());
        try t.expectEqual(c.short, p9rand());
        try t.expectEqual(c.bounded, try p9nrand(1073741824));
        try t.expectEqual(c.wide, try p9lnrand(99999999));
        try t.expectEqual(c.bits, @as(u64, @bitCast(p9frand())));
        for (0..607) |_| _ = p9lrand();
        try t.expectEqual(c.last, p9lrand());
    }
    p9srand(-mask);
    _ = try truerand(t.io);
    try t.expectEqual(cases[1].long, p9lrand());
}
