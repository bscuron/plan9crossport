// Read embedded DWARF from ELF, PE and Mach-O without requiring the host's executable format.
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

fn machMagic(data: Str) ?u32 {
    if (data.len < 4) return null;
    const m = std.macho;
    const magic = std.mem.readInt(u32, data[0..4], .little);
    return switch (magic) {
        m.MH_MAGIC, m.MH_CIGAM, m.MH_MAGIC_64, m.MH_CIGAM_64 => magic,
        else => null,
    };
}

fn universalMagic(data: Str) ?u32 {
    if (data.len < 4) return null;
    const m = std.macho;
    const magic = std.mem.readInt(u32, data[0..4], .big);
    return switch (magic) {
        m.FAT_MAGIC, m.FAT_CIGAM, m.FAT_MAGIC_64, m.FAT_CIGAM_64 => magic,
        else => null,
    };
}

// Universal binaries store offsets relative to their containers. Once selected,
// the individual Mach-O image uses offsets relative to the start of its slice.
fn universal(data: Str, magic: u32) !Str {
    const m = std.macho;
    const order: std.builtin.Endian = if (magic == m.FAT_CIGAM or magic == m.FAT_CIGAM_64) .little else .big;
    const wide = magic == m.FAT_MAGIC_64 or magic == m.FAT_CIGAM_64;
    if (data.len < 8) return error.InvalidMachO;
    const count = std.mem.readInt(u32, data[4..8], order);
    const stride: usize = if (wide) 32 else 20;
    if (count > (data.len - 8) / stride) return error.InvalidMachO;
    const cpu: u32 = switch (@import("builtin").cpu.arch) {
        .x86_64 => m.CPU_TYPE_X86_64,
        .aarch64 => m.CPU_TYPE_ARM64,
        .x86 => 7,
        .arm => 12,
        else => 0,
    };
    var first: ?Str = null;
    for (0..count) |i| {
        const entry = data[8 + i * stride ..][0..stride];
        const arch = std.mem.readInt(u32, entry[0..4], order);
        const off: u64 = if (wide) std.mem.readInt(u64, entry[8..16], order) else std.mem.readInt(u32, entry[8..12], order);
        const size: u64 = if (wide) std.mem.readInt(u64, entry[16..24], order) else std.mem.readInt(u32, entry[12..16], order);
        if (off < 8 + count * stride) return error.InvalidMachO;
        const slice = try region(data, off, size);
        const inner = machMagic(slice) orelse continue;
        const inner_order: std.builtin.Endian = if (inner == m.MH_CIGAM or inner == m.MH_CIGAM_64) .big else .little;
        if (slice.len < 8 or std.mem.readInt(u32, slice[4..8], inner_order) != arch) return error.InvalidMachO;
        if (cpu == arch) return slice;
        if (first == null) first = slice;
    }
    return first orelse error.InvalidMachO;
}

pub fn executable(magic: Str) bool {
    return std.mem.eql(u8, magic, std.elf.MAGIC) or std.mem.startsWith(u8, magic, "MZ") or machMagic(magic) != null or universalMagic(magic) != null;
}

fn machSections(data: Str, magic: u32, dwarf: *Dwarf) !Header {
    const m = std.macho;
    const wide = magic == m.MH_MAGIC_64 or magic == m.MH_CIGAM_64;
    const order: std.builtin.Endian = if (magic == m.MH_CIGAM or magic == m.MH_CIGAM_64) .big else .little;
    const head = try region(data, 0, if (wide) 32 else 28);
    const count = std.mem.readInt(u32, head[16..20], order);
    var commands = try region(data, head.len, std.mem.readInt(u32, head[20..24], order));
    for (0..count) |_| {
        if (commands.len < 8) return error.InvalidMachO;
        const cmd = std.mem.readInt(u32, commands[0..4], order);
        const len = std.mem.readInt(u32, commands[4..8], order);
        if (len < 8 or len > commands.len) return error.InvalidMachO;
        const segment = commands[0..len];
        commands = commands[len..];
        if (cmd != @as(u32, if (wide) 0x19 else 1)) continue;
        const prefix: usize = if (wide) 72 else 56;
        const stride: usize = if (wide) 80 else 68;
        if (segment.len < prefix) return error.InvalidMachO;
        const n = std.mem.readInt(u32, segment[prefix - 8 ..][0..4], order);
        if (n > (segment.len - prefix) / stride) return error.InvalidMachO;
        for (0..n) |i| {
            const sect = segment[prefix + i * stride ..][0..stride];
            if (!std.mem.eql(u8, std.mem.sliceTo(sect[16..32], 0), "__DWARF")) continue;
            const name = std.mem.sliceTo(sect[0..16], 0);
            if (!std.mem.startsWith(u8, name, "__debug_")) continue;
            const size: u64 = if (wide) std.mem.readInt(u64, sect[40..48], order) else std.mem.readInt(u32, sect[36..40], order);
            const file_pos: usize = if (wide) 48 else 40;
            const offset = std.mem.readInt(u32, sect[file_pos..][0..4], order);
            const id = if (std.mem.eql(u8, name, "__debug_str_offs")) Dwarf.Section.Id.debug_str_offsets else std.meta.stringToEnum(Dwarf.Section.Id, name[2..]) orelse continue;
            dwarf.sections[@backingInt(id)] = .{ .data = try region(data, offset, size), .owned = false };
        }
    }
    return .{ .endian = order };
}

pub fn sections(data: Str, dwarf: *Dwarf, stabs: ?*Stabs) !?Header {
    if (universalMagic(data)) |magic| {
        const slice = try universal(data, magic);
        return try machSections(slice, machMagic(slice).?, dwarf);
    }
    if (machMagic(data)) |magic| return try machSections(data, magic, dwarf);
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

test "Mach-O rejects zero length commands and PE validates its header pointer" {
    var d: Dwarf = .{};
    var data: [64]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], std.macho.MH_MAGIC_64, .big);
    std.mem.writeInt(u32, data[16..20], 1, .big);
    std.mem.writeInt(u32, data[20..24], 8, .big);
    try std.testing.expectError(error.InvalidMachO, sections(&data, &d, null));
    @memcpy(data[0..2], "MZ");
    std.mem.writeInt(u32, data[60..64], 0xfffffffe, .little);
    try std.testing.expectError(error.InvalidSection, sections(&data, &d, null));
}
