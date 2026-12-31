// Read embedded DWARF from ELF and PE without requiring the host's executable format.
const std = @import("std");
const Str = []const u8;
const Dwarf = std.debug.Dwarf;

fn section(data: Str, hdr: std.elf.Elf64_Shdr) !Str {
    if (hdr.sh_offset > data.len or hdr.sh_size > data.len - hdr.sh_offset) return error.InvalidSection;
    return data[@intCast(hdr.sh_offset)..][0..@intCast(hdr.sh_size)];
}

pub const Stabs = struct { records: Str = "", strings: Str = "" };

const Header = struct { endian: std.builtin.Endian };

fn attach(dwarf: *Dwarf, name: Str, bytes: Str) void {
    if (!std.mem.startsWith(u8, name, ".debug_")) return;
    const id = std.meta.stringToEnum(Dwarf.Section.Id, name[1..]) orelse return;
    dwarf.sections[@backingInt(id)] = .{ .data = bytes, .owned = false };
}

fn region(data: Str, start: u64, size: u64) !Str {
    if (start > data.len or size > data.len - start) return error.InvalidSection;
    return data[@intCast(start)..][0..@intCast(size)];
}

// PE/COFF long section names are decimal offsets into the string table
// following the symbols. Executable section data is padded to file alignment.
fn peSections(data: Str, dwarf: *Dwarf) !Header {
    if (data.len < 64) return error.InvalidPe;
    const off = std.mem.readInt(u32, data[60..64], .little);
    const pe = try region(data, off, 24);
    if (!std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return error.InvalidPe;
    const count = std.mem.readInt(u16, pe[6..8], .little);
    const sym: u64 = std.mem.readInt(u32, pe[12..16], .little);
    const nsyms: u64 = std.mem.readInt(u32, pe[16..20], .little);
    const optional = std.mem.readInt(u16, pe[20..22], .little);
    const base = @as(u64, off) + 24;
    if (optional < 2) return error.InvalidPe;
    const magic = std.mem.readInt(u16, (try region(data, base, 2))[0..2], .little);
    if (magic != 0x10b and magic != 0x20b) return error.InvalidPe;
    const records = try region(data, base + optional, @as(u64, count) * 40);
    if (sym == 0) return .{ .endian = .little };
    const table = sym + 18 * nsyms;
    const length = std.mem.readInt(u32, (try region(data, table, 4))[0..4], .little);
    const names = try region(data, table, length);
    for (0..count) |i| {
        const s = records[i * 40 ..][0..40];
        if (s[0] != '/') continue;
        const index = std.fmt.parseInt(u32, std.mem.sliceTo(s[1..8], 0), 10) catch continue;
        if (index < 4 or index >= names.len) continue;
        const name = std.mem.sliceTo(names[index..], 0);
        if (!std.mem.startsWith(u8, name, ".debug_")) continue;
        const size = std.mem.readInt(u32, s[8..12], .little);
        const raw = std.mem.readInt(u32, s[16..20], .little);
        const offset = std.mem.readInt(u32, s[20..24], .little);
        if (raw != 0) attach(dwarf, name, try region(data, offset, if (size == 0) raw else @min(raw, size)));
    }
    return .{ .endian = .little };
}

pub fn sections(data: Str, dwarf: *Dwarf, stabs: ?*Stabs) !?Header {
    if (std.mem.startsWith(u8, data, "MZ")) return try peSections(data, dwarf);
    var r = std.Io.Reader.fixed(data);
    const hdr = try std.elf.Header.read(&r);
    const size: u64 = if (hdr.is_64) 64 else 40;
    if (hdr.shoff > data.len or hdr.shnum > (data.len - hdr.shoff) / size or hdr.shstrndx >= hdr.shnum) return null;
    var it = hdr.iterateSectionHeadersBuffer(data);
    it.index = hdr.shstrndx;
    const strings = try section(data, (try it.next()) orelse return null);
    it.index = 0;
    while (try it.next()) |sh| {
        if (sh.sh_name >= strings.len) continue;
        const name = std.mem.sliceTo(strings[sh.sh_name..], 0);
        if (stabs) |s| {
            if (std.mem.eql(u8, name, ".stab")) s.records = try section(data, sh);
            if (std.mem.eql(u8, name, ".stabstr")) s.strings = try section(data, sh);
        }
        if (!std.mem.startsWith(u8, name, ".debug_") or sh.sh_flags & 0x800 != 0) continue;
        attach(dwarf, name, try section(data, sh));
    }
    return .{ .endian = hdr.endian };
}

pub fn source(a: std.mem.Allocator, data: Str, names: []const Str) !?std.debug.SourceLocation {
    var dwarf: Dwarf = .{};
    defer dwarf.deinit(a);
    const hdr = try sections(data, &dwarf, null) orelse return null;
    if (dwarf.section(.debug_info) == null or dwarf.section(.debug_abbrev) == null or dwarf.section(.debug_line) == null) return null;
    try dwarf.open(a, hdr.endian);
    for (names) |name| {
        for (dwarf.func_list.items) |func| {
            if (!std.mem.eql(u8, func.name orelse continue, name)) continue;
            const addr = (func.pc_range orelse continue).start;
            const unit = dwarf.findCompileUnit(hdr.endian, addr) catch continue;
            return dwarf.getLineNumberInfo(a, a, hdr.endian, unit, addr) catch continue;
        }
    }
    return null;
}
