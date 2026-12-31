// Read embedded DWARF from ELF without requiring the host's executable format.
const std = @import("std");
const Str = []const u8;
const Dwarf = std.debug.Dwarf;

fn section(data: Str, hdr: std.elf.Elf64_Shdr) !Str {
    if (hdr.sh_offset > data.len or hdr.sh_size > data.len - hdr.sh_offset) return error.InvalidSection;
    return data[@intCast(hdr.sh_offset)..][0..@intCast(hdr.sh_size)];
}

pub const Stabs = struct { records: Str = "", strings: Str = "" };

pub fn sections(data: Str, dwarf: *Dwarf, stabs: ?*Stabs) !?std.elf.Header {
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
        const id = std.meta.stringToEnum(Dwarf.Section.Id, name[1..]) orelse continue;
        dwarf.sections[@backingInt(id)] = .{ .data = try section(data, sh), .owned = false };
    }
    return hdr;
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
