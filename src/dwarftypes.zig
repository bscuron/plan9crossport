// Decode type and symbol entries without requiring line tables or host-sized pointers.
const std = @import("std");
const D = std.dwarf;
const F = D.FORM;
const T = D.TAG;
const R = std.Io.Reader;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Endian = std.builtin.Endian;

pub const Entry = struct {
    tag: u64,
    name: Str = "",
    ref: u64 = 0,
    size: u64 = 0,
    encoding: u64 = 0,
    value: u64 = 0,
    parent: ?usize,
    alias: Str = "",
    generation: usize = 0,
    anonymous: bool = false,
    children: std.ArrayList(usize) = .empty,
    pub fn aggregate(e: Entry) bool {
        return e.tag == T.structure_type or e.tag == T.union_type or e.tag == T.class_type;
    }
};
const Attribute = struct { id: u64, form: u64, constant: u64 = 0 };
const Abbrev = struct { tag: u64, children: bool, attrs: std.ArrayList(Attribute) = .empty };
const Table = std.AutoHashMapUnmanaged(u64, Abbrev);
fn abbreviations(a: Alloc, bytes: Str) !Table {
    var r = R.fixed(bytes);
    var table: Table = .empty;
    while (true) {
        const key = try r.takeLeb128(u64);
        if (key == 0) return table;
        var ab: Abbrev = .{ .tag = try r.takeLeb128(u64), .children = try r.takeByte() != 0 };
        while (true) {
            const id = try r.takeLeb128(u64);
            const form = try r.takeLeb128(u64);
            if (id == 0 and form == 0) break;
            try ab.attrs.append(a, .{ .id = id, .form = form, .constant = if (form == F.implicit_const) @bitCast(try r.takeLeb128(i64)) else 0 });
        }
        try table.put(a, key, ab);
    }
}
fn at(s: Str, i: u64) !Str {
    if (i >= s.len) return error.InvalidOffset;
    return s[@intCast(i)..];
}
fn string(s: Str, i: u64) !Str {
    const tail = try at(s, i);
    return tail[0 .. std.mem.indexOfScalar(u8, tail, 0) orelse return error.InvalidString];
}
const Unit = struct {
    start: u64,
    endian: Endian,
    width: usize,
    addr: u8,
    version: u16,
    strings: Str,
    offsets: Str,
    base: u64 = 0,
    fn attr(u: *Unit, r: *R, e: *Entry, spec: Attribute) !void {
        const f = if (spec.form == F.indirect) try r.takeLeb128(u64) else spec.form;
        const n: u64 = switch (f) {
            F.data1, F.flag, F.ref1, F.strx1, F.addrx1 => try r.takeByte(),
            F.data2, F.ref2, F.strx2, F.addrx2 => try r.takeInt(u16, u.endian),
            F.strx3, F.addrx3 => try r.takeInt(u24, u.endian),
            F.data4, F.ref4, F.strx4, F.addrx4, F.ref_sup4 => try r.takeInt(u32, u.endian),
            F.data8, F.ref8, F.ref_sig8, F.ref_sup8 => try r.takeInt(u64, u.endian),
            F.addr => try r.takeVarInt(u64, u.endian, u.addr),
            F.ref_addr => try r.takeVarInt(u64, u.endian, if (u.version == 2) u.addr else u.width),
            F.sec_offset, F.strp, F.line_strp, F.strp_sup => try r.takeVarInt(u64, u.endian, u.width),
            F.udata, F.ref_udata, F.strx, F.addrx, F.loclistx, F.rnglistx => try r.takeLeb128(u64),
            F.sdata => @bitCast(try r.takeLeb128(i64)),
            F.implicit_const => spec.constant,
            F.flag_present => 1,
            F.string => {
                const v = try r.takeSentinel(0);
                if (spec.id == D.AT.name) e.name = v;
                return;
            },
            F.block, F.block1, F.block2, F.block4, F.exprloc, F.data16 => {
                const len: usize = switch (f) {
                    F.data16 => 16,
                    F.block1 => try r.takeByte(),
                    F.block2 => try r.takeInt(u16, u.endian),
                    F.block4 => try r.takeInt(u32, u.endian),
                    else => try r.takeLeb128(usize),
                };
                if (len > r.bufferedLen()) return error.InvalidBlock;
                var block = R.fixed(try r.take(len));
                if (spec.id == D.AT.data_member_location and len != 0 and try block.takeByte() == D.OP.plus_uconst) e.value = try block.takeLeb128(u64);
                return;
            },
            else => return error.UnsupportedForm,
        };
        switch (spec.id) {
            D.AT.name => switch (f) {
                F.strp => e.name = try string(u.strings, n),
                F.strx, F.strx1, F.strx2, F.strx3, F.strx4 => {
                    if (e.tag == T.compile_unit) return;
                    const pos = try std.math.add(u64, u.base, try std.math.mul(u64, n, u.width));
                    var off = R.fixed(try at(u.offsets, pos));
                    e.name = try string(u.strings, try off.takeVarInt(u64, u.endian, u.width));
                },
                else => {},
            },
            D.AT.str_offsets_base => u.base = n,
            D.AT.type => e.ref = if (f == F.ref_addr) n else try std.math.add(u64, u.start, n),
            D.AT.byte_size => e.size = n,
            D.AT.encoding => e.encoding = n,
            D.AT.const_value, D.AT.data_member_location => e.value = n,
            else => {},
        }
    }
};

pub const Types = struct {
    entries: std.ArrayList(Entry) = .empty,
    index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    pub fn resolve(t: *const Types, ref: u64) ?*Entry {
        var key = ref;
        for (0..64) |_| {
            const entry = &t.entries.items[t.index.get(key) orelse return null];
            switch (entry.tag) {
                T.typedef, T.const_type, T.volatile_type, T.restrict_type => key = entry.ref,
                else => return entry,
            }
        }
        return null;
    }
    pub fn read(t: *Types, a: Alloc, d: std.debug.Dwarf, endian: Endian) !void {
        const info = d.section(.debug_info) orelse return;
        const abbrev = d.section(.debug_abbrev) orelse return error.MissingAbbrev;
        var all = R.fixed(info);
        var tables: std.AutoHashMapUnmanaged(u64, Table) = .empty;
        while (all.bufferedLen() != 0) {
            const start = all.seek;
            const h = try std.debug.Dwarf.readUnitHeader(&all, endian);
            if (h.unit_length > all.bufferedLen()) return error.InvalidUnit;
            if (h.unit_length == 0) continue;
            const body = all.seek;
            var r = R.fixed(try all.take(@intCast(h.unit_length)));
            const version = try r.takeInt(u16, endian);
            if (version < 2 or version > 5) return error.InvalidVersion;
            const width: usize = if (h.header_length == 4) 4 else 8;
            if (version == 5 and try r.takeByte() != 1) continue;
            var addr = if (version == 5) try r.takeByte() else @as(u8, 0);
            const off = try r.takeVarInt(u64, endian, width);
            if (version < 5) addr = try r.takeByte();
            if (addr != 4 and addr != 8) return error.InvalidAddressSize;
            var u: Unit = .{ .start = start, .endian = endian, .width = width, .addr = addr, .version = version, .strings = d.section(.debug_str) orelse "", .offsets = d.section(.debug_str_offsets) orelse "" };
            const table = try tables.getOrPut(a, off);
            if (!table.found_existing) table.value_ptr.* = try abbreviations(a, try at(abbrev, off));
            var parent: ?usize = null;
            while (r.bufferedLen() != 0) {
                const key = body + r.seek;
                const code = try r.takeLeb128(u64);
                if (code == 0) {
                    if (parent) |p| parent = t.entries.items[p].parent;
                    continue;
                }
                const ab = table.value_ptr.get(code) orelse return error.InvalidCode;
                var e: Entry = .{ .tag = ab.tag, .parent = parent };
                for (ab.attrs.items) |spec| try u.attr(&r, &e, spec);
                const i = t.entries.items.len;
                if (parent) |p| if (e.tag == T.member or e.tag == T.enumerator) {
                    try t.entries.items[p].children.append(a, i);
                };
                try t.index.put(a, key, i);
                try t.entries.append(a, e);
                if (ab.children) parent = i;
            }
        }
        for (t.entries.items) |e| if (e.tag == T.typedef) {
            const target = t.resolve(e.ref) orelse continue;
            if (target.alias.len == 0) target.alias = e.name;
        };
    }
};

test "32 bit DWARF, relative references and cyclic aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const abbrev = [_]u8{ 1, T.typedef, 0, D.AT.type, F.ref1, 0, 0, 2, T.base_type, 0, D.AT.name, F.string, 0, 0, 0 };
    const info = [_]u8{ 16, 0, 0, 0, 2, 0, 0, 0, 0, 0, 4, 1, 13, 2, 'i', 'n', 't', 0, 1, 18 };
    var d: std.debug.Dwarf = .{};
    d.sections[@backingInt(std.debug.Dwarf.Section.Id.debug_info)] = .{ .data = &info, .owned = false };
    d.sections[@backingInt(std.debug.Dwarf.Section.Id.debug_abbrev)] = .{ .data = &abbrev, .owned = false };
    var types: Types = .{};
    try types.read(a, d, .little);
    try std.testing.expectEqualStrings("int", types.resolve(11).?.name);
    try std.testing.expect(types.resolve(18) == null);
    d.sections[@backingInt(std.debug.Dwarf.Section.Id.debug_info)].?.data = info[0..19];
    try std.testing.expectError(error.InvalidUnit, types.read(a, d, .little));
}
