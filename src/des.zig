// Legacy single-block DES for Plan 9 authentication compatibility.
const std = @import("std");

// DES tables number bits from 1 at the most significant end.
const initial = [_]u8{
    58, 50, 42, 34, 26, 18, 10, 2,
    60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6,
    64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9,  1,
    59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5,
    63, 55, 47, 39, 31, 23, 15, 7,
};
const final = blk: {
    var inverse: [64]u8 = undefined;
    for (initial, 1..) |bit, i| inverse[bit - 1] = i;
    break :blk inverse;
};
const pc1 = [_]u8{
    57, 49, 41, 33, 25, 17, 9,
    1,  58, 50, 42, 34, 26, 18,
    10, 2,  59, 51, 43, 35, 27,
    19, 11, 3,  60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15,
    7,  62, 54, 46, 38, 30, 22,
    14, 6,  61, 53, 45, 37, 29,
    21, 13, 5,  28, 20, 12, 4,
};
const pc2 = [_]u8{
    14, 17, 11, 24, 1,  5,
    3,  28, 15, 6,  21, 10,
    23, 19, 12, 4,  26, 8,
    16, 7,  27, 20, 13, 2,
    41, 52, 31, 37, 47, 55,
    30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53,
    46, 42, 50, 36, 29, 32,
};
const expansion = [_]u8{
    32, 1,  2,  3,  4,  5,
    4,  5,  6,  7,  8,  9,
    8,  9,  10, 11, 12, 13,
    12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21,
    20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29,
    28, 29, 30, 31, 32, 1,
};
const p = [_]u8{
    16, 7,  20, 21, 29, 12, 28, 17,
    1,  15, 23, 26, 5,  18, 31, 10,
    2,  8,  24, 14, 32, 27, 3,  9,
    19, 13, 30, 6,  22, 11, 4,  25,
};

// Each hex digit is a column, starting with column zero on the left.
const boxes = [8][4]u64{
    .{ 0xe4d12fb83a6c5907, 0x0f74e2d1a6cb9538, 0x41e8d62bfc973a50, 0xfc8249175b3ea06d },
    .{ 0xf18e6b34972dc05a, 0x3d47f28ec01a69b5, 0x0e7ba4d158c6932f, 0xd8a13f42b67c05e9 },
    .{ 0xa09e63f51dc7b428, 0xd709346a285ecbf1, 0xd6498f30b12c5ae7, 0x1ad069874fe3b52c },
    .{ 0x7de3069a1285bc4f, 0xd8b56f03472c1ae9, 0xa690cb7df13e5284, 0x3f06a1d8945bc72e },
    .{ 0x2c417ab6853fd0e9, 0xeb2c47d150fa3986, 0x421bad78f9c5630e, 0xb8c71e2d6f09a453 },
    .{ 0xc1af92680d34e75b, 0xaf427c9561de0b38, 0x9ef528c3704a1db6, 0x432c95fabe17608d },
    .{ 0x4b2ef08d3c975a61, 0xd0b7491ae35c2f86, 0x14bdc37eaf680592, 0x6bd814a7950fe23c },
    .{ 0xd2846fb1a93e50c7, 0x1fd8a374c56b0e92, 0x7b419ce206adf358, 0x21e74a8dfc90356b },
};

fn permute(input: anytype, table: []const u8) u64 {
    var result: u64 = 0;
    for (table) |bit| {
        const shift = @bitSizeOf(@TypeOf(input)) - bit;
        result = (result << 1) | ((input >> @intCast(shift)) & 1);
    }
    return result;
}

fn round(right: u32, subkey: u64) u32 {
    var bits = permute(right, &expansion) ^ subkey;
    var substitutions: u32 = 0;
    for (&boxes) |*box| {
        const group: u6 = @truncate(bits >> 42);
        bits <<= 6;
        const row = (group >> 4 & 2) | (group & 1);
        const column = (group >> 1) & 15;
        // Read all four rows to avoid indexing memory with key bits.
        var digit: u4 = 0;
        for (box, 0..) |line, i| {
            const mask = 0 -% @as(u4, @intFromBool(row == i));
            digit |= @as(u4, @truncate(line >> ((15 - column) * 4))) & mask;
        }
        substitutions = (substitutions << 4) | digit;
    }
    return @intCast(permute(substitutions, &p));
}

/// Plan 9 packs the eight seven-bit key groups without DES parity bits.
pub fn encryptBlock(key: *const [7]u8, block: *[8]u8) void {
    // PC-1 already discards parity. Adjust its indices for the packed key.
    const packed_pc1 = comptime blk: {
        var table = pc1;
        for (&table) |*bit| bit.* -= bit.* / 8;
        break :blk table;
    };
    const k = permute(std.mem.readInt(u56, key, .big), &packed_pc1);
    var c: u28 = @truncate(k >> 28);
    var d: u28 = @truncate(k);
    const data = permute(std.mem.readInt(u64, block, .big), &initial);
    var left: u32 = @truncate(data >> 32);
    var right: u32 = @truncate(data);
    for ([_]u5{ 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 }) |rotation| {
        c = std.math.rotl(u28, c, rotation);
        d = std.math.rotl(u28, d, rotation);
        const subkey = permute((@as(u56, c) << 28) | d, &pc2);
        const next = left ^ round(right, subkey);
        left = right;
        right = next;
    }
    const result = permute((@as(u64, right) << 32) | left, &final);
    std.mem.writeInt(u64, block, result, .big);
}

test "DES known answers with Plan 9 packed keys" {
    const Case = struct { key: u56, plain: u64, cipher: u64 };
    for ([_]Case{
        // 0x133457799bbcdff1 with parity removed.
        .{ .key = 0x12695bc9b7b7f8, .plain = 0x0123456789abcdef, .cipher = 0x85e813540f0ab405 },
        .{ .key = 0, .plain = 0, .cipher = 0x8ca64de9c1b123a7 },
        .{ .key = 0, .plain = 0x8000000000000000, .cipher = 0x95f8a5e5dd31d900 },
    }) |case| {
        var key: [7]u8 = undefined;
        var block: [8]u8 = undefined;
        std.mem.writeInt(u56, &key, case.key, .big);
        std.mem.writeInt(u64, &block, case.plain, .big);
        encryptBlock(&key, &block);
        try std.testing.expectEqual(case.cipher, std.mem.readInt(u64, &block, .big));
    }
}
