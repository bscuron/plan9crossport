// Local files only. Decode the file's own byte order and word size.
const std = @import("std");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Segment = struct {
    kind: Str,
    base: u64,
    size: u64,
    offset: u64,
    zero: bool = false,
};
fn integer(bytes: Str, order: Endian) u64 {
    var v: u64 = 0;
    for (0..bytes.len) |i| v = v << 8 | bytes[if (order == .big) i else bytes.len - 1 - i];
    return v;
}
fn field(bytes: Str, off: u64, n: u64) !Str {
    if (off > bytes.len or n > bytes.len - off) return error.BadImage;
    return bytes[@intCast(off)..][0..@intCast(n)];
}
pub const Symbol = struct {
    name: Str,
    address: u64,
    length: u64,
    kind: u8,

    fn before(_: void, l: Symbol, r: Symbol) bool {
        return l.address < r.address;
    }
};
pub const Image = struct {
    filename: Str = "-",
    data: Str = "",
    elf: bool = false,
    machine: Str = "unknown",
    order: Endian = .little,
    ptr_size: u8 = 4,
    segments: []Segment = &.{},
    symbols: []const Symbol = &.{},

    pub fn init(a: Alloc, path: Str, data: Str) !Image {
        var result = Image{ .filename = path, .data = data };
        if (!std.mem.startsWith(u8, data, "\x7fELF")) {
            result.segments = try a.dupe(Segment, &.{.{ .kind = "data", .base = 0, .size = data.len, .offset = 0 }});
            return result;
        }
        const header = try field(data, 0, if (data.len > 4 and data[4] == 2) 64 else 52);
        const wide = switch (header[4]) {
            1 => false,
            2 => true,
            else => return error.BadImage,
        };
        const order: Endian = switch (header[5]) {
            1 => .little,
            2 => .big,
            else => return error.BadImage,
        };
        result.elf = true;
        result.order = order;
        result.ptr_size = if (wide) 8 else 4;
        result.machine = switch (integer(header[18..20], order)) {
            3 => "386",
            40 => "arm",
            62 => "amd64",
            183 => "arm64",
            243 => "riscv",
            else => "unknown",
        };
        const ph = integer(if (wide) header[32..40] else header[28..32], order);
        const size = integer(if (wide) header[54..56] else header[42..44], order);
        const count = integer(if (wide) header[56..58] else header[44..46], order);
        if (count != 0 and size < @as(u64, if (wide) 56 else 32)) return error.BadImage;
        const table = try field(data, ph, size * count);
        var segs: std.ArrayList(Segment) = .empty;
        for (0..@as(usize, @intCast(count))) |i| {
            const record = table[@intCast(i * size)..];
            if (integer(record[0..4], order) != 1) continue;
            const flags = integer(if (wide) record[4..8] else record[24..28], order);
            const off = integer(if (wide) record[8..16] else record[4..8], order);
            const base = integer(if (wide) record[16..24] else record[8..12], order);
            const bytes = integer(if (wide) record[32..40] else record[16..20], order);
            const length = integer(if (wide) record[40..48] else record[20..24], order);
            if (bytes > length or length > std.math.maxInt(u64) - base) return error.BadImage;
            _ = try field(data, off, bytes);
            if (bytes != 0) try segs.append(a, .{ .kind = if (flags & 1 != 0) "text" else "data", .base = base, .offset = off, .size = bytes });
            if (length > bytes) try segs.append(a, .{ .kind = "zero", .base = base + bytes, .offset = 0, .size = length - bytes, .zero = true });
        }
        result.segments = try segs.toOwnedSlice(a);
        result.symbols = try result.readSymbols(a, header, wide);
        return result;
    }
    pub fn separateMap(im: Image, a: Alloc) !Image {
        var other = im;
        other.segments = try a.dupe(Segment, im.segments);
        return other;
    }
    pub fn relocate(im: Image, name: Str, start: u64, end: u64, off: u64) !void {
        for (im.segments) |*seg| {
            if (!std.mem.eql(u8, name, seg.kind)) continue;
            if (end < start) return error.MapEnd;
            if (!seg.zero and (off > im.data.len or end - start > im.data.len - off)) return error.MapOffset;
            seg.base = start;
            seg.size = end - start;
            seg.offset = off;
            return;
        }
        return error.Map;
    }
    pub fn read(im: Image, at: u64, n: usize) !u64 {
        if (n > 8) return error.Unmapped;
        var bytes: [8]u8 = undefined;
        for (0..n) |i| {
            const pos = std.math.add(u64, at, i) catch return error.Unmapped;
            for (im.segments) |seg| {
                if (pos < seg.base or pos - seg.base >= seg.size) continue;
                bytes[i] = if (seg.zero) 0 else im.data[@intCast(seg.offset + (pos - seg.base))];
                break;
            } else return error.Unmapped;
        }
        return integer(bytes[0..n], im.order);
    }
    fn contents(im: Image, section: Str, wide: bool) !Str {
        const start = integer(if (wide) section[24..32] else section[16..20], im.order);
        const length = integer(if (wide) section[32..40] else section[20..24], im.order);
        return field(im.data, start, length);
    }
    fn readSymbols(im: Image, a: Alloc, h: Str, wide: bool) ![]const Symbol {
        const sh = integer(if (wide) h[40..48] else h[32..36], im.order);
        const size = integer(if (wide) h[58..60] else h[46..48], im.order);
        const count = integer(if (wide) h[60..62] else h[48..50], im.order);
        if (count == 0) return &.{};
        if (size < @as(u64, if (wide) 64 else 40)) return error.BadImage;
        const table = try field(im.data, sh, size * count);
        var symbols: std.ArrayList(Symbol) = .empty;
        // Prefer the complete table and fall back to dynamic exports on stripped binaries.
        for ([_]u32{ 2, 11 }) |kind| {
            for (0..@as(usize, @intCast(count))) |i| {
                const section = table[@intCast(i * size)..];
                if (integer(section[4..8], im.order) != kind) continue;
                const index = integer(if (wide) section[40..44] else section[24..28], im.order);
                if (index >= count) return error.BadImage;
                const strings = try im.contents(table[@intCast(index * size)..], wide);
                const entries = try im.contents(section, wide);
                const step = integer(if (wide) section[56..64] else section[36..40], im.order);
                if (step < @as(u64, if (wide) 24 else 16) or entries.len % step != 0) return error.BadImage;
                for (0..@as(usize, @intCast(entries.len / step))) |k| {
                    const item = entries[@intCast(k * step)..];
                    const info = item[if (wide) @as(usize, 4) else 12];
                    const idx = integer(if (wide) item[6..8] else item[14..16], im.order);
                    if (idx == 0 or idx >= count) continue;
                    const name_at = integer(item[0..4], im.order);
                    if (name_at >= strings.len) return error.BadImage;
                    const name = std.mem.sliceTo(strings[@intCast(name_at)..], 0);
                    if (name.len == 0) continue;
                    const object = table[@intCast(idx * size)..];
                    const tag: u8 = switch (info & 15) {
                        1 => if (integer(object[4..8], im.order) == 8) 'B' else 'D',
                        2 => 'T',
                        else => continue,
                    };
                    try symbols.append(a, .{ .name = name, .address = integer(if (wide) item[8..16] else item[4..8], im.order), .length = integer(if (wide) item[16..24] else item[8..12], im.order), .kind = if (info >> 4 == 0) std.ascii.toLower(tag) else tag });
                }
            }
            if (symbols.items.len != 0) break;
        }
        std.mem.sort(Symbol, symbols.items, {}, Symbol.before);
        return symbols.toOwnedSlice(a);
    }
    pub fn nameAt(im: Image, value: u64) ?Symbol {
        var lo: usize = 0;
        var hi = im.symbols.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (im.symbols[mid].address > value) hi = mid else lo = mid + 1;
        }
        if (lo == 0) return null;
        const sym = im.symbols[lo - 1];
        return if (value - sym.address < @max(1, sym.length)) sym else null;
    }
    pub fn symbol(im: Image, name: Str) ?u64 {
        for (im.symbols) |sym| if (std.mem.eql(u8, sym.name, name)) return sym.address;
        return null;
    }
    pub fn list(im: Image, out: *std.Io.Writer) !void {
        for (im.symbols) |sym| {
            var buf: [24]u8 = undefined;
            const label = if (sym.address == 0) "0" else try std.fmt.bufPrint(&buf, "0x{x}", .{sym.address});
            try out.print("{s:>8} {c} {s}\n", .{ label, sym.kind, sym.name });
        }
    }
    pub fn maps(primary: Image, data: Image, out: *std.Io.Writer) !void {
        for ("?/", [_]Image{ primary, data }) |c, im| {
            try out.print("{c} map           \t`{s}'\n", .{ c, if (c == '?') im.filename else "-" });
            for (im.segments) |seg| {
                try out.print("{s}       \t", .{seg.kind});
                for ([_]u64{ seg.base, seg.base + seg.size, seg.offset }) |v| {
                    var buf: [24]u8 = undefined;
                    const text = if (v == 0) "0" else try std.fmt.bufPrint(&buf, "0x{x}", .{v});
                    try out.print("{s:<16} ", .{text});
                }
                try out.print("{s}\n", .{if (seg.zero) "" else im.filename});
            }
        }
    }
};
test "raw image and short ELF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const im = try Image.init(arena.allocator(), "data", "ABCD");
    try std.testing.expectEqual(@as(u64, 0x44434241), try im.read(0, 4));
    try std.testing.expectError(error.Unmapped, im.read(2, 4));
    try std.testing.expectError(error.BadImage, Image.init(arena.allocator(), "bad", "\x7fELF"));
}

test "32 bit big-endian load segment and zero-filled tail" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var data: [88]u8 = @splat(0);
    @memcpy(data[0..6], "\x7fELF\x01\x02");
    std.mem.writeInt(u32, data[28..32], 52, .big);
    std.mem.writeInt(u16, data[42..44], 32, .big);
    std.mem.writeInt(u16, data[44..46], 1, .big);
    for ([_]u32{ 1, 84, 0x1000, 0x1000, 4, 8, 6, 4 }, 0..) |v, i| std.mem.writeInt(u32, data[52 + i * 4 ..][0..4], v, .big);
    @memcpy(data[84..], "abcd");
    const im = try Image.init(arena.allocator(), "fixture", &data);
    try t.expectEqual(0x61626364, try im.read(0x1000, 4));
    try t.expectEqual(0x63640000, try im.read(0x1002, 4));
    try t.expectError(error.Unmapped, im.read(0x1007, 2));
    data[56] = 255;
    try t.expectError(error.BadImage, Image.init(arena.allocator(), "truncated", &data));
}
