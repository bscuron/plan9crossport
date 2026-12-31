// Plan 9 dc uses a decimal scale and truncates discarded digits toward zero.
// Intermediate limbs belong to the caller's per-operation scratch arena.
const std = @import("std");
const Big = std.math.big.int.Managed;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Number = struct {
    mantissa: Big,
    scale: usize = 0,

    pub fn integer(a: Allocator, value: anytype) !Number {
        return .{ .mantissa = try Big.initSet(a, value) };
    }

    pub fn clone(n: Number, a: Allocator) !Number {
        return .{ .mantissa = try n.mantissa.cloneWithDifferentAllocator(a), .scale = n.scale };
    }

    pub fn deinit(n: *Number) void {
        n.mantissa.deinit();
    }

    pub fn parse(a: Allocator, text: []const u8, base: i32) !Number {
        var value = try Big.initSet(a, 0);
        const radix = try Big.initSet(a, base);
        var scale: usize = 0;
        var fraction = false;
        for (text) |c| {
            if (c == '_') continue;
            if (c == '.') {
                fraction = true;
                continue;
            }
            if (fraction) {
                if (scale >= 99) continue;
                scale += 1;
            }
            const d = try std.fmt.charToDigit(c, 16);
            try value.mul(&value, &radix);
            try value.addScalar(&value, d);
        }
        if (text.len != 0 and text[0] == '_' and !value.eqlZero()) value.negate();
        if (scale > 0 and base != 10) {
            if (base == 0) return error.DivZero;
            const denominator = try power(a, base, scale);
            const numerator = try shift(a, value, scale);
            var rem = try Big.init(a);
            try value.divTrunc(&rem, &numerator, &denominator);
        }
        return .{ .mantissa = value, .scale = scale };
    }

    fn power(a: Allocator, base: i32, n: usize) !Big {
        var result = try Big.init(a);
        const b = try Big.initSet(a, base);
        try result.pow(&b, @intCast(n));
        return result;
    }

    fn shift(a: Allocator, value: Big, n: usize) !Big {
        if (n == 0) return value;
        const factor = try power(a, 10, n);
        var result = try Big.init(a);
        try result.mul(&value, &factor);
        return result;
    }

    fn rescale(n: Number, a: Allocator, scale: usize) !Big {
        if (scale >= n.scale) return shift(a, n.mantissa, scale - n.scale);
        var result = try Big.init(a);
        var rem = try Big.init(a);
        const factor = try power(a, 10, n.scale - scale);
        try result.divTrunc(&rem, &n.mantissa, &factor);
        return result;
    }

    pub fn int(n: Number, a: Allocator) !i64 {
        return (try n.rescale(a, 0)).toInt(i64);
    }

    pub fn length(n: Number, a: Allocator) !usize {
        if (n.mantissa.eqlZero()) return 0;
        return (try n.mantissa.toConst().abs().toStringAlloc(a, 10, .lower)).len;
    }

    pub fn order(lhs: Number, a: Allocator, rhs: Number) !std.math.Order {
        const scale = @max(lhs.scale, rhs.scale);
        return (try lhs.rescale(a, scale)).order(try rhs.rescale(a, scale));
    }

    pub fn sqrt(n: Number, a: Allocator, k: usize) !Number {
        const scale = @max(n.scale, k);
        var result = try Big.init(a);
        const x = try n.rescale(a, scale * 2);
        try result.sqrt(&x);
        return .{ .mantissa = result, .scale = scale };
    }

    pub fn binary(lhs: Number, a: Allocator, op: u8, rhs: Number, k: usize) anyerror!Number {
        const common = @max(lhs.scale, rhs.scale);
        var result = try Big.init(a);
        switch (op) {
            '+', '-' => {
                const x = try lhs.rescale(a, common);
                const y = try rhs.rescale(a, common);
                if (op == '+') try result.add(&x, &y) else try result.sub(&x, &y);
                return .{ .mantissa = result, .scale = common };
            },
            '*' => {
                try result.mul(&lhs.mantissa, &rhs.mantissa);
                const product = Number{ .mantissa = result, .scale = lhs.scale + rhs.scale };
                const scale = @min(product.scale, @max(common, k));
                return .{ .mantissa = try product.rescale(a, scale), .scale = scale };
            },
            '/', '%' => {
                if (rhs.mantissa.eqlZero()) return error.DivZero;
                const scale = @max(lhs.scale, rhs.scale + k);
                const x = try lhs.rescale(a, scale);
                const y = try rhs.rescale(a, scale - k);
                var rem = try Big.init(a);
                try result.divTrunc(&rem, &x, &y);
                return if (op == '/') .{ .mantissa = result, .scale = k } else .{ .mantissa = rem, .scale = scale };
            },
            '^' => {
                if (rhs.scale != 0) return error.FractionalExponent;
                const exp = rhs.mantissa.toInt(i32) catch return error.ExponentTooBig;
                if (@abs(exp) > 9999) return error.ExponentTooBig;
                try result.pow(&lhs.mantissa, @abs(exp));
                const raised = Number{ .mantissa = result, .scale = lhs.scale * @abs(exp) };
                const scale = @min(raised.scale, @max(lhs.scale, k));
                const truncated = Number{ .mantissa = try raised.rescale(a, scale), .scale = scale };
                if (exp < 0) return (try integer(a, 1)).binary(a, '/', truncated, k);
                return truncated;
            },
            else => unreachable,
        }
    }

    fn decimal(n: Number, a: Allocator, out: *Writer) !void {
        const digits = try n.mantissa.toConst().abs().toStringAlloc(a, 10, .lower);
        const end = digits.len -| n.scale;
        try out.writeAll(digits[0..end]);
        if (n.scale > 0) {
            // The leading base-100 digit straddles the decimal point at odd scales.
            if (n.scale % 2 == 1 and digits.len == n.scale) try out.writeByte('0');
            try out.writeByte('.');
            try out.splatByteAll('0', n.scale -| digits.len);
            try out.writeAll(digits[end..]);
        }
    }

    fn fieldWidth(base: i32) usize {
        if (base >= -1 and base <= 16) return 1;
        return std.fmt.count("{d}", .{@abs(base) - 1}) + @as(usize, if (base < 0) 2 else 1);
    }

    fn digit(out: *Writer, d: i64, base: i32, fraction: bool) !void {
        if (base > 0 and base <= 16) return out.writeByte("0123456789abcdef"[@intCast(d)]);
        const width = fieldWidth(base) - 1;
        const len = std.fmt.count("{d}", .{d});
        if (!fraction) try out.writeByte(' ');
        if (d < 0) try out.writeByte('-');
        try out.splatByteAll('0', width -| len);
        try out.print("{d}", .{@abs(d)});
        if (fraction) try out.writeByte(' ');
    }

    fn otherBase(n: Number, a: Allocator, out: *Writer, base: i32, k: usize) !void {
        var value = try n.clone(a);
        value.mantissa.abs();
        const radix = try Big.initSet(a, base);
        const factor = try power(a, 10, k);
        const scaled = try value.rescale(a, k);
        var whole = try Big.init(a);
        var frac = try Big.init(a);
        try whole.divTrunc(&frac, &scaled, &factor);
        var quotient = try Big.init(a);
        var rem = try Big.init(a);
        var digits: std.ArrayList(i64) = .empty;
        while (!whole.eqlZero()) {
            try quotient.divTrunc(&rem, &whole, &radix);
            try digits.append(a, try rem.toInt(i64));
            std.mem.swap(Big, &whole, &quotient);
        }
        while (digits.pop()) |d| try digit(out, d, base, false);
        if (k > 0) {
            try out.writeByte('.');
            // lib9's log2 helper starts at 31 even on LP64 hosts.
            const ratio = if (@bitSizeOf(usize) == 64) 29 else 3;
            const bits = std.math.log2_int(usize, @abs(base));
            const div = if (@bitSizeOf(usize) == 64) 32 -| bits else bits;
            const places = (k * ratio + k * ratio / 10) / @max(1, div);
            const odd = base < 0 and k % 2 != 0;
            const tenth = if (odd) try power(a, 10, k - 1) else undefined;
            const short = if (base < 0 and k >= 2) try power(a, 10, k - 2 - k % 2) else undefined;
            for (0..@max(1, places)) |_| {
                try frac.mul(&frac, &radix);
                // With no higher base-100 limbs the sign remains part of
                // the fractional block and is used in the next product.
                if (base < 0 and k >= 2 and !frac.isPositive() and frac.toConst().abs().order(short.toConst()) != .gt) {
                    try digit(out, 0, base, true);
                    continue;
                }
                try quotient.divFloor(&rem, &frac, &factor);
                var d = try quotient.toInt(i64);
                // dc removes complete base-100 limbs, then truncates the
                // remaining decimal digit toward zero at an odd scale.
                if (odd and d < 0 and rem.order(tenth) != .lt) d += 1;
                try digit(out, d, base, true);
                std.mem.swap(Big, &frac, &rem);
            }
        }
    }

    pub fn print(n: Number, a: Allocator, out: *Writer, base: i32, k: usize) !void {
        if (n.mantissa.eqlZero()) return out.writeAll("0\n");
        if (base >= -1 and base <= 1) {
            var count = @abs(try n.int(a));
            var room: usize = 70;
            if (!n.mantissa.isPositive()) {
                try out.writeByte('-');
                room -= 1;
            }
            while (count != 0) {
                const size: usize = @intCast(@min(count, room));
                try out.splatByteAll(if (base == -1) 'd' else '1', size);
                count -= size;
                if (size == room) try out.writeAll("\\\n");
                room = 70;
            }
            return out.writeByte('\n');
        }
        var text = Writer.Allocating.init(a);
        if (!n.mantissa.isPositive()) try text.writer.writeByte('-');
        if (base == 10) try n.decimal(a, &text.writer) else try n.otherBase(a, &text.writer, base, k);
        const s = text.written();
        const len = if (base == 10) try n.length(a) else 0;
        var count: usize = if (len % 2 == 1 and n.scale < len) 1 else 0;
        const width = fieldWidth(base);
        const line = 70 / width * width;
        for (s) |c| {
            try out.writeByte(c);
            count += 1;
            if (count == line) {
                try out.writeAll("\\\n");
                count = 0;
            }
        }
        try out.writeByte('\n');
    }
};

test "fixed decimal arithmetic truncates at the requested scale" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = try Number.integer(a, 2);
    const three = try Number.integer(a, 3);
    const ten = try Number.integer(a, 10);
    var out = Writer.Allocating.init(a);
    try (try two.sqrt(a, 20)).print(a, &out.writer, 10, 20);
    try (try two.binary(a, '/', three, 5)).print(a, &out.writer, 10, 5);
    try (try ten.binary(a, '^', try Number.integer(a, 40), 0)).print(a, &out.writer, 10, 0);
    try std.testing.expectEqualStrings("1.41421356237309504880\n0.66666\n10000000000000000000000000000000000000000\n", out.written());
}
