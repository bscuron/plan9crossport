// Plan 9 multiprecision integer conversions. The public integer owns its
// limbs. Release each constructor result with deinit().
const std = @import("std");
const Alloc = std.mem.Allocator;
const Str = []const u8;
pub const mpint = std.math.big.int.Managed;

pub fn itomp(a: Alloc, v: i32) !mpint {
    return mpint.initSet(a, v);
}
pub fn uitomp(a: Alloc, v: u32) !mpint {
    return mpint.initSet(a, v);
}
pub fn vtomp(a: Alloc, v: i64) !mpint {
    return mpint.initSet(a, v);
}
pub fn uvtomp(a: Alloc, v: u64) !mpint {
    return mpint.initSet(a, v);
}
fn clamp(n: mpint, comptime T: type) T {
    return n.toInt(T) catch if (n.isPositive()) std.math.maxInt(T) else std.math.minInt(T);
}
pub fn mptoi(n: mpint) i32 {
    return clamp(n, i32);
}
pub fn mptoui(n: mpint) u32 {
    return clamp(n, u32);
}
pub fn mptov(n: mpint) i64 {
    return clamp(n, i64);
}
pub fn mptouv(n: mpint) u64 {
    // Unlike mptoui, mptouv reads the magnitude, and its overflow
    // sentinel is the largest signed vlong.
    return n.toConst().abs().toInt(u64) catch std.math.maxInt(i64);
}

fn fromBytes(a: Alloc, data: Str, order: std.builtin.Endian) !mpint {
    if (data.len == 0) return mpint.init(a);
    const bits = try std.math.mul(usize, data.len, 8);
    var n = try mpint.initCapacity(a, std.math.divCeil(usize, bits, @bitSizeOf(std.math.big.Limb)) catch unreachable);
    var m = n.toMutable();
    m.readTwosComplement(data, bits, order, .unsigned);
    n.setMetadata(true, m.len);
    return n;
}
pub fn betomp(a: Alloc, data: Str) !mpint {
    return fromBytes(a, data, .big);
}
pub fn letomp(a: Alloc, data: Str) !mpint {
    return fromBytes(a, data, .little);
}

fn byteLen(n: mpint) usize {
    return (n.bitCountAbs() + 7) / 8;
}
fn toBytes(n: mpint, buf: []u8, order: std.builtin.Endian) !usize {
    @memset(buf, 0);
    const len = byteLen(n);
    if (buf.len == 0 or buf.len < len) return error.NoSpaceLeft;
    if (len == 0) return if (order == .big) 1 else 0;
    n.toConst().abs().writeTwosComplement(buf[0..len], order);
    return len;
}
pub fn mptobe(n: mpint, buf: []u8) !usize {
    return toBytes(n, buf, .big);
}
pub fn mptole(n: mpint, buf: []u8) !usize {
    return toBytes(n, buf, .little);
}

const base32 = "23456789abcdefghijkmnpqrstuvwxyz";
const base64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
pub const Parsed = struct { value: mpint, rest: Str };

pub fn strtomp(a: Alloc, text: Str, base: u8) !Parsed {
    var s = std.mem.trimStart(u8, text, " \t");
    const digits = std.mem.trimStart(u8, s, "-");
    const neg = (s.len - digits.len) % 2 == 1;
    const alphabet: Str = switch (base) {
        10 => "0123456789",
        32 => base32,
        64 => base64,
        else => "0123456789ABCDEFabcdef",
    };
    s = digits;
    while (s.len > 0 and std.mem.findScalar(u8, alphabet, s[0]) != null) s = s[1..];
    const token = digits[0 .. digits.len - s.len];
    if (token.len == 0) return error.InvalidNumber;
    var n = if (base == 32 or base == 64) blk: {
        const width: u4 = if (base == 32) 5 else 6;
        if (base == 32) switch (token.len % 8) {
            1, 3, 6 => return error.InvalidNumber,
            else => {},
        };
        const buf = try a.alloc(u8, token.len);
        defer a.free(buf);
        var bits: u16 = 0;
        var count: u4 = 0;
        var len: usize = 0;
        for (token) |c| {
            bits = bits << width | @as(u16, @intCast(std.mem.findScalar(u8, alphabet, c).?));
            count += width;
            if (count >= 8) {
                count -= 8;
                buf[len] = @truncate(bits >> count);
                len += 1;
            }
        }
        break :blk try betomp(a, buf[0..len]);
    } else blk: {
        var v = try mpint.init(a);
        errdefer v.deinit();
        try v.setString(if (base == 10) 10 else 16, token);
        break :blk v;
    };
    n.setSign(!neg);
    return .{ .value = n, .rest = s };
}

pub fn mptoa(a: Alloc, n: mpint, base: u8) ![]u8 {
    if (base != 32 and base != 64) return n.toString(a, if (base == 10) 10 else 16, .upper);
    const len = @max(1, byteLen(n));
    // enc32 historically accepts only five-byte groups. mpfmt appends
    // zero bytes to the magnitude before encoding its final group.
    const padded = if (base == 32) (len + 4) / 5 * 5 else len;
    const buf = try a.alloc(u8, padded);
    defer a.free(buf);
    _ = try mptobe(n, buf);
    const encoder = std.base64.standard.Encoder;
    const size = if (base == 32) padded / 5 * 8 else encoder.calcSize(len);
    const start: usize = @intFromBool(!n.isPositive());
    const out = try a.alloc(u8, start + size);
    if (start != 0) out[0] = '-';
    if (base == 64) {
        _ = encoder.encode(out[start..], buf);
    } else {
        for (0..padded / 5) |i| {
            var group = std.mem.readInt(u40, buf[i * 5 ..][0..5], .big);
            for (0..8) |j| {
                out[start + i * 8 + 7 - j] = base32[@intCast(group & 31)];
                group >>= 5;
            }
        }
    }
    return out;
}

test "Plan 9 integer conversion, sign, suffix and saturation" {
    const t = std.testing;
    var parsed = try strtomp(t.allocator, " \t---123456789abcdef01!", 16);
    defer parsed.value.deinit();
    const n = parsed.value;
    try t.expectEqualStrings("!", parsed.rest);
    for ([_]u8{ 10, 16, 32, 64 }, [_]Str{ "-20988295479420645121", "-123456789ABCDEF01", "-26jnctwbph8yy2a2", "-ASNFZ4mrze8B" }) |base, expected| {
        const text = try mptoa(t.allocator, n, base);
        defer t.allocator.free(text);
        try t.expectEqualStrings(expected, text);
    }
    try t.expectEqual(std.math.minInt(i32), mptoi(n));
    try t.expectEqual(0, mptoui(n));
    try t.expectEqual(std.math.minInt(i64), mptov(n));
    try t.expectEqual(std.math.maxInt(i64), mptouv(n));
    var b: [12]u8 = undefined;
    try t.expectEqual(9, try mptobe(n, &b));
    try t.expectEqualSlices(u8, &.{ 1, 35, 69, 103, 137, 171, 205, 239, 1, 0, 0, 0 }, &b);
    try t.expectEqual(9, try mptole(n, &b));
    var v = try letomp(t.allocator, &b);
    defer v.deinit();
    try t.expectEqual(.eq, n.orderAbs(v));
    try t.expectError(error.NoSpaceLeft, mptobe(v, b[0..8]));
}
test "Plan 9 zero widths and byte-alphabet inputs" {
    const t = std.testing;
    var zero = try itomp(t.allocator, 0);
    defer zero.deinit();
    var buf: [8]u8 = undefined;
    try t.expectEqual(1, try mptobe(zero, &buf));
    try t.expectEqual(0, try mptole(zero, &buf));
    var parsed = try strtomp(t.allocator, "q80=", 64);
    defer parsed.value.deinit();
    try t.expectEqualStrings("=", parsed.rest);
    try t.expectEqual(43981, mptoi(parsed.value));
    var b32 = try strtomp(t.allocator, "ph8i2222", 32);
    defer b32.value.deinit();
    try t.expectEqual(0xabcd000000, mptouv(b32.value));
}

pub fn mpnew(a: Alloc, bits: usize) !mpint {
    return mpint.initCapacity(a, std.math.divCeil(usize, bits, @bitSizeOf(std.math.big.Limb)) catch unreachable);
}
pub const mpfree = mpint.deinit;
pub const mpcopy = mpint.clone;
pub const mpsignif = mpint.bitCountAbs;
pub fn mplowbits0(n: mpint) usize {
    if (n.eqlZero()) return 0;
    return n.toConst().ctz(n.bitCountAbs());
}
pub fn mpassign(n: *const mpint, dest: *mpint) !void {
    if (n != dest) try dest.copy(n.toConst());
}
pub fn mpcmp(x: mpint, y: mpint) i32 {
    return switch (x.order(y)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}
pub fn mpadd(x: *const mpint, y: *const mpint, result: *mpint) !void {
    try result.add(x, y);
}
pub fn mpsub(x: *const mpint, y: *const mpint, result: *mpint) !void {
    try result.sub(x, y);
}
pub fn mpmul(x: *const mpint, y: *const mpint, result: *mpint) !void {
    try result.mul(x, y);
}

pub fn mpdiv(x: *const mpint, y: *const mpint, quotient: ?*mpint, remainder: ?*mpint) !void {
    if (y.eqlZero()) return error.DivisionByZero;
    if (quotient != null and quotient == remainder) return error.SameOutput;
    // Permit either result to reuse either input.
    var q = try mpint.init(if (quotient) |n| n.allocator else x.allocator);
    defer q.deinit();
    var r = try mpint.init(if (remainder) |n| n.allocator else x.allocator);
    defer r.deinit();
    try q.divTrunc(&r, x, y);
    if (quotient) |n| q.swap(n);
    if (remainder) |n| r.swap(n);
}
pub fn mpmod(x: *const mpint, y: *const mpint, result: *mpint) !void {
    var r = try mpint.init(result.allocator);
    defer r.deinit();
    try mpdiv(x, y, null, &r);
    if (!r.isPositive()) try r.add(&r, y);
    r.swap(result);
}

fn shift(n: *const mpint, left: bool, amount: usize, result: *mpint) !void {
    if (left) return result.shiftLeft(n, amount);
    // Plan 9 shifts the magnitude and reapplies the sign, so negative
    // odd numbers round toward zero.
    var mag = n.*;
    mag.abs();
    var tmp = try mpint.init(result.allocator);
    defer tmp.deinit();
    try tmp.shiftRight(&mag, amount);
    if (!n.isPositive() and !tmp.eqlZero()) tmp.negate();
    tmp.swap(result);
}
pub fn mpleft(n: *const mpint, bits: i32, result: *mpint) !void {
    try shift(n, bits >= 0, @abs(bits), result);
}
pub fn mpright(n: *const mpint, bits: i32, result: *mpint) !void {
    try shift(n, bits < 0, @abs(bits), result);
}

test "libmp signed arithmetic and in-place shifts match Plan 9" {
    const t = std.testing;
    var x = try itomp(t.allocator, -137);
    defer mpfree(&x);
    var y = try uitomp(t.allocator, 5);
    defer mpfree(&y);
    var q = try mpnew(t.allocator, 128);
    defer mpfree(&q);
    var r = try mpcopy(y);
    defer mpfree(&r);
    try mpdiv(&x, &y, &q, &r);
    try t.expectEqual(-27, mptoi(q));
    try t.expectEqual(-2, mptoi(r));
    try mpmul(&q, &y, &q);
    try mpadd(&q, &r, &q);
    try t.expectEqual(0, mpcmp(x, q));
    try mpmod(&x, &y, &r);
    try t.expectEqual(3, mptoi(r));
    try mpright(&x, 2, &x);
    try t.expectEqual(-34, mptoi(x));
    try t.expectEqual(6, mpsignif(x));
    try t.expectEqual(1, mplowbits0(x));
    try mpleft(&x, -1, &x);
    try t.expectEqual(-17, mptoi(x));
    try mpassign(&x, &q);
    try mpsub(&x, &q, &r);
    try t.expectError(error.DivisionByZero, mpdiv(&x, &r, &q, null));
    try mpleft(&x, 140, &x);
    try t.expectEqual(140, mplowbits0(x));
    try mpdiv(&x, &q, &x, &q);
    try t.expectEqual(141, mpsignif(x));
    try t.expect(q.eqlZero());
}
