// A CID CMap maps variable-length codes to glyph indices. Preserve the
// original bytes separately for the ToUnicode CMap and text spacing.
const std = @import("std");
const pdf = @import("document.zig");
const Str = []const u8;
const eq = pdf.eq;
const CMap = @This();
pub const Code = struct {
    value: u32,
    len: u8 = 1,
    pub fn key(c: Code) u64 {
        return (@as(u64, c.len) << 32) | c.value;
    }
    pub fn parse(token: Str) !Code {
        var bytes = try pdf.ByteString.init(token);
        var result = Code{ .value = 0, .len = 0 };
        while (try bytes.next()) |byte| {
            if (result.len >= 4) return error.BadCMap;
            result.append(byte);
        }
        if (result.len == 0) return error.BadCMap;
        return result;
    }
    pub fn append(c: *Code, byte: u8) void {
        c.value = (c.value << 8) | byte;
        c.len += 1;
    }
};
const Range = struct {
    first: u64,
    last: u64,
    cid: u16 = 0,
    fn less(_: void, a: Range, b: Range) bool {
        return a.first < b.first;
    }
    fn order(list: []Range) !void {
        std.mem.sort(Range, list, {}, less);
        for (list, 0..) |r, i| if (i != 0 and list[i - 1].last >= r.first) return error.BadCMap;
    }
    fn find(list: []const Range, c: Code) ?Range {
        const k = c.key();
        var lo: usize = 0;
        var hi = list.len;
        while (lo < hi) {
            const i = lo + (hi - lo) / 2;
            const r = list[i];
            if (k < r.first) hi = i else if (k > r.last) lo = i + 1 else return r;
        }
        return null;
    }
};
spaces: []const Range,
entries: []const Range,
vertical: bool,
identity: bool,

pub fn parse(a: std.mem.Allocator, stream: Str) !CMap {
    var spaces: std.ArrayList(Range) = .empty;
    var entries: std.ArrayList(Range) = .empty;
    var vertical = false;
    var identity = false;
    var it = pdf.Lexer{ .data = stream };
    while (it.next()) |op| {
        if (eq(op, "/WMode")) {
            vertical = eq(it.next() orelse return error.BadCMap, "1");
            continue;
        }
        if (eq(op, "/Identity-H") or eq(op, "/Identity-V")) {
            var look = it;
            if (eq(look.next() orelse "", "usecmap")) {
                vertical = eq(op, "/Identity-V");
                identity = true;
            }
            continue;
        }
        const space = eq(op, "begincodespacerange");
        const single = eq(op, "begincidchar");
        if (!space and !single and !eq(op, "begincidrange")) continue;
        const list = if (space) &spaces else &entries;
        while (true) {
            const token = it.next() orelse return error.BadCMap;
            if (eq(token, if (space) "endcodespacerange" else if (single) "endcidchar" else "endcidrange")) break;
            if (list.items.len >= 65536) return error.BadCMap;
            const first = try Code.parse(token);
            const last = if (single) first else try Code.parse(it.next() orelse return error.BadCMap);
            if (first.len != last.len or last.value < first.value) return error.BadCMap;
            const base = if (space) 0 else try std.fmt.parseInt(u16, it.next() orelse return error.BadCMap, 10);
            if (!space and last.value - first.value > 65535 - base) return error.BadCMap;
            try list.append(a, .{ .first = first.key(), .last = last.key(), .cid = base });
        }
    }
    try Range.order(spaces.items);
    try Range.order(entries.items);
    if (spaces.items.len == 0 and !identity) return error.BadCMap;
    return .{ .spaces = spaces.items, .entries = entries.items, .vertical = vertical, .identity = identity };
}

pub fn read(m: CMap, bytes: *pdf.ByteString, c: *Code) !u16 {
    while (Range.find(m.spaces, c.*) == null and !(m.identity and c.len == 2)) {
        if (c.len == 4) return error.BadCMap;
        c.append(try bytes.next() orelse return error.TruncatedCID);
    }
    if (Range.find(m.entries, c.*)) |r| return r.cid + @as(u16, @intCast(c.key() - r.first));
    return if (m.identity and c.len == 2) @intCast(c.value) else 0;
}

test "CID CMap rejects ambiguous ranges and out-of-range glyphs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.BadCMap, parse(arena.allocator(), "2 begincodespacerange <00><7f> <10><30> endcodespacerange"));
    try t.expectError(error.BadCMap, parse(arena.allocator(), "1 begincidrange <00><ff> 65535 endcidrange"));
}
