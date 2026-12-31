const std = @import("std");
const limit = 1 << 53;

fn number(text: []const u8) f64 {
    const input = std.mem.trim(u8, text, " \t\r\n");
    var end: usize = 0;
    if (end < input.len and (input[end] == '+' or input[end] == '-')) end += 1;
    while (end < input.len and std.ascii.isDigit(input[end])) end += 1;
    if (end < input.len and input[end] == '.') {
        end += 1;
        while (end < input.len and std.ascii.isDigit(input[end])) end += 1;
    }
    if (end < input.len and (input[end] == 'e' or input[end] == 'E')) {
        var exp = end + 1;
        if (exp < input.len and (input[exp] == '+' or input[exp] == '-')) exp += 1;
        while (exp < input.len and std.ascii.isDigit(input[exp])) {
            exp += 1;
            end = exp;
        }
    }
    return std.fmt.parseFloat(f64, input[0..end]) catch 0;
}

pub fn run(args: []const [:0]const u8, out: *std.Io.Writer) !u8 {
    if (args.len == 0) {
        std.debug.print("usage: primes starting [ending]\n", .{});
        return 1;
    }
    const start = number(args[0]);
    const stop = if (args.len > 1) number(args[1]) else limit;
    if (args.len > 1 and stop < start) return 0;
    if (start < 0 or start > limit or stop > limit) {
        std.debug.print("limits exceeded\n", .{});
        return 1;
    }
    // The reference compares the first primes against the exact lower
    // bound, then rounds down to an even number and starts at the next odd.
    var base: u64 = if (start < 230) @intFromFloat(@ceil(start)) else @as(u64, @intFromFloat(start)) | 1;
    base = @max(base, 2);
    const last: u64 = @intFromFloat(stop);
    while (base <= last) {
        var composite: [8000]bool = @splat(false);
        const high = @min(last, base + composite.len - 1);
        var d: u64 = 2;
        while (d * d <= high) : (d += 1) {
            var n = @max(d * d, (base + d - 1) / d * d);
            while (n <= high) : (n += d) composite[@intCast(n - base)] = true;
        }
        for (composite[0..@intCast(high - base + 1)], 0..) |marked, i| {
            if (marked) continue;
            try out.print("{d}\n", .{base + i});
            if (last == limit) return 0;
        }
        base = high + 1;
    }
    return 0;
}
