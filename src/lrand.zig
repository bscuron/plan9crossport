// Mitchell-Reeds generator used by lib9's srand and lrand.
const Generator = @This();

state: [607]u32 = undefined,
tap: usize = 0,
feed: usize = 607 - 273,

pub fn init(seed: i64) Generator {
    var g = Generator{};
    var x: u64 = @intCast(@mod(seed, 2147483647));
    if (x == 0) x = 89482311;
    for (0..g.state.len + 20) |i| {
        x = (x * 48271) % 2147483647;
        if (i >= 20) g.state[i - 20] = @intCast(x);
    }
    return g;
}

pub fn next(g: *Generator) u32 {
    g.tap = if (g.tap == 0) g.state.len - 1 else g.tap - 1;
    g.feed = if (g.feed == 0) g.state.len - 1 else g.feed - 1;
    g.state[g.feed] = (g.state[g.feed] + g.state[g.tap]) & 0x7fffffff;
    return g.state[g.feed];
}
