// Decode C STABS descriptors into the same graph as the DWARF reader.
// Each compilation unit has a separate namespace for (file,type) pairs.
const std = @import("std");
const dt = @import("dwarftypes.zig");
const Str = []const u8;
const T = std.dwarf.TAG;
const Context = struct {
    a: std.mem.Allocator,
    types: dt.Types = .{},
    ids: std.AutoHashMapUnmanaged([2]i64, u64) = .empty,
    scope: ?usize = null,
    input: Str = "",

    fn add(c: *Context, e: dt.Entry) !usize {
        const i = c.types.entries.items.len;
        try c.types.entries.append(c.a, e);
        try c.types.index.put(c.a, i + 1, i);
        return i;
    }
    fn consume(c: *Context, ch: u8) bool {
        if (c.input.len == 0 or c.input[0] != ch) return false;
        c.input = c.input[1..];
        return true;
    }
    fn expect(c: *Context, ch: u8) !void {
        if (!c.consume(ch)) return error.InvalidDescriptor;
    }
    fn until(c: *Context, ch: u8) !Str {
        const i = std.mem.indexOfScalar(u8, c.input, ch) orelse return error.InvalidDescriptor;
        const s = c.input[0..i];
        c.input = c.input[i + 1 ..];
        return s;
    }
    fn int(c: *Context) !i64 {
        const s = c.input;
        _ = c.consume('-');
        while (c.input.len != 0 and std.ascii.isDigit(c.input[0])) c.input = c.input[1..];
        return std.fmt.parseInt(i64, s[0 .. s.len - c.input.len], 10);
    }
    fn id(c: *Context) !u64 {
        const pair = c.consume('(');
        const first = try c.int();
        var second: i64 = 0;
        if (pair) {
            try c.expect(',');
            second = try c.int();
            try c.expect(')');
        }
        const slot = try c.ids.getOrPut(c.a, .{ first, second });
        if (!slot.found_existing) slot.value_ptr.* = 1 + try c.add(.{ .tag = T.unspecified_type, .parent = null });
        return slot.value_ptr.*;
    }
    fn parse(c: *Context, depth: u8) anyerror!u64 {
        if (depth > 64) return error.DeepType;
        const key = try c.id();
        if (!c.consume('=')) return key;
        while (c.consume('@')) _ = try c.until(';');
        if (c.input.len == 0) return error.InvalidDescriptor;
        const definition = c.input;
        const kind = c.input[0];
        c.input = c.input[1..];
        const idx: usize = @intCast(key - 1);
        var e: dt.Entry = .{ .tag = T.unspecified_type, .parent = null };
        switch (kind) {
            's', 'u', 'e' => {
                e.tag = switch (kind) {
                    's' => T.structure_type,
                    'u' => T.union_type,
                    else => T.enumeration_type,
                };
                // Preserve the original STABS printer's raw bit offsets and zero size.
                if (kind != 'e') _ = try c.int();
                while (!c.consume(';')) {
                    const name = try c.until(':');
                    var member: dt.Entry = .{ .tag = T.enumerator, .name = name, .parent = idx };
                    if (kind == 'e') {
                        member.value = @bitCast(try c.int());
                        try c.expect(',');
                    } else {
                        member.tag = T.member;
                        member.ref = try c.parse(depth + 1);
                        try c.expect(',');
                        member.value = @bitCast(try c.int());
                        try c.expect(',');
                        _ = try c.int();
                        try c.expect(';');
                    }
                    try e.children.append(c.a, try c.add(member));
                }
            },
            'b' => {
                const signed = c.consume('s');
                if (!signed) try c.expect('u');
                _ = c.consume('c');
                e.tag = T.base_type;
                e.encoding = if (signed) 5 else 0;
                e.size = try std.fmt.parseInt(u64, try c.until(';'), 10);
                _ = try c.until(';');
                _ = try c.until(';');
            },
            'R' => {
                _ = try c.until(';');
                e.tag = T.base_type;
                e.encoding = 4;
                e.size = try std.fmt.parseInt(u64, try c.until(';'), 10);
            },
            'r' => {
                _ = try c.parse(depth + 1);
                try c.expect(';');
                const lo = try c.until(';');
                const hi = try c.until(';');
                e.tag = T.base_type;
                if (std.mem.eql(u8, hi, "0") and (std.mem.eql(u8, lo, "4") or std.mem.eql(u8, lo, "8"))) {
                    e.size = lo[0] - '0';
                    e.encoding = 4;
                } else {
                    const bits = std.fmt.parseInt(u64, hi, 10) catch std.math.maxInt(u64);
                    e.size = if (bits <= 255) 1 else if (bits <= 65535) 2 else if (bits <= 4294967295) 4 else 8;
                    e.encoding = 5;
                }
            },
            '*', '&', 'A', 'k', 'B', 'f', '0'...'9', '(' => {
                e.tag = switch (kind) {
                    '*', '&', 'A' => T.pointer_type,
                    'k' => T.const_type,
                    'B' => T.volatile_type,
                    'f' => T.subroutine_type,
                    else => T.typedef,
                };
                if (e.tag == T.typedef) c.input = definition;
                e.ref = try c.parse(depth + 1);
            },
            'a', 'P' => {
                try c.expect('r');
                _ = try c.parse(depth + 1);
                try c.expect(';');
                _ = try c.until(';');
                _ = try c.until(';');
                e.tag = T.pointer_type;
                e.ref = try c.parse(depth + 1);
            },
            else => return error.UnsupportedDescriptor,
        }
        c.types.entries.items[idx] = e;
        return key;
    }
    fn symbol(c: *Context, kind: u8, s: Str) !void {
        if (kind == 0x64) {
            c.ids.clearRetainingCapacity();
            c.scope = null;
            return;
        }
        if (kind == 0x24 and s.len == 0) c.scope = null;
        switch (kind) {
            0x20, 0x24, 0x40, 0x26, 0x28, 0x80, 0xa0 => {},
            else => return,
        }
        c.input = s;
        const name = try c.until(':');
        if (c.input.len == 0) return;
        const tag = c.input[0];
        if (std.ascii.isAlphabetic(tag)) c.input = c.input[1..];
        if (tag == 'T') _ = c.consume('t');
        const key = try c.parse(0);
        if (tag == 'T' or tag == 't') {
            if (c.types.resolve(key)) |e| if (e.alias.len == 0) {
                e.alias = name;
            };
        } else if (kind == 0x24) {
            c.scope = try c.add(.{ .tag = T.subprogram, .parent = null, .name = name });
        } else {
            _ = try c.add(.{ .tag = T.variable, .ref = key, .name = name, .parent = if (kind == 0x20) null else c.scope });
        }
    }
};

pub fn read(a: std.mem.Allocator, s: @import("mach.zig").Stabs, endian: std.builtin.Endian) !dt.Types {
    var c: Context = .{ .a = a };
    var r = std.Io.Reader.fixed(s.records);
    var base: usize = 0;
    var next: usize = 0;
    var pending: std.ArrayList(u8) = .empty;
    while (r.bufferedLen() != 0) {
        const off = try r.takeInt(u32, endian);
        const kind = try r.takeByte();
        _ = try r.take(3);
        const value = try r.takeInt(u32, endian);
        if (kind == 0) {
            base = next;
            next = try std.math.add(usize, next, value);
            continue;
        }
        if (base >= s.strings.len or off >= s.strings.len - base) return error.InvalidStringOffset;
        var text = std.mem.sliceTo(s.strings[base + off ..], 0);
        if (std.mem.endsWith(u8, text, "\\")) {
            try pending.appendSlice(a, text[0 .. text.len - 1]);
            continue;
        }
        if (pending.items.len != 0) {
            try pending.appendSlice(a, text);
            text = pending.items;
            pending = .empty;
        }
        c.symbol(kind, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
    }
    return c.types;
}
