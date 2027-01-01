const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const Str = []const u8;
const metadata = @import("metadata.zig");
const fmtString = @import("utf.zig").fmtString;
const Entry = struct {
    path: Str,
    mtime: i64,

    fn newer(_: void, a: Entry, b: Entry) bool {
        return a.mtime > b.mtime;
    }
};

extern "c" fn strerror(code: c_int) [*:0]const u8;

// crackhdr reads four bytes before setting the Plan 9 error string.
// A shorter input consequently reports the previous error.
const Diagnostics = struct {
    last: Str,
    buf: [128]u8 = undefined,

    fn report(d: *Diagnostics, entry: Entry, explicit: bool, message: Str) void {
        d.last = message;
        if (explicit) std.debug.print("{f}: {s}\n", .{ fmtString(entry.path), message });
    }

    fn unknown(d: *Diagnostics, entry: Entry, explicit: bool, comptime fmt: Str, args: anytype) void {
        const message = std.fmt.bufPrint(&d.buf, "unknown file type: " ++ fmt, args) catch unreachable;
        d.report(entry, explicit, message);
    }
};

fn inspect(io: Io, entry: Entry, explicit: bool, out: *Io.Writer, diag: *Diagnostics) !void {
    const file = Io.Dir.cwd().openFile(io, entry.path, .{}) catch |err| return diag.report(entry, explicit, metadata.errorText(err));
    defer file.close(io);
    var buf: [512]u8 = undefined;
    var reader = file.reader(io, &buf);
    const input = &reader.interface;
    const magic = input.peek(4) catch return diag.report(entry, explicit, diag.last);
    const mismatch = "unknown file type: magic doesn't match";
    if (!std.mem.eql(u8, magic, std.elf.MAGIC)) return diag.report(entry, explicit, mismatch);
    // elfinit reads the larger header for either class and checks
    // that the two version fields agree.
    const raw = input.peek(64) catch return diag.report(entry, explicit, mismatch);
    if (raw[4] != 1 and raw[4] != 2) return diag.unknown(entry, explicit, "bad ELF class - not 32-bit, 64-bit", .{});
    const endian: std.builtin.Endian = switch (raw[5]) {
        1 => .little,
        2 => .big,
        else => return diag.unknown(entry, explicit, "bad ELF encoding - not LSB, MSB", .{}),
    };
    const version = std.mem.readInt(u32, raw[20..24], endian);
    if (raw[6] != version) return diag.unknown(entry, explicit, "bad ELF encoding - version mismatch {x:0>2} and {x:0>8}", .{ raw[6], version });
    const hdr = if (raw[4] == 1)
        std.elf.Header.init(try input.takeStruct(std.elf.Elf32_Ehdr, endian), endian)
    else
        std.elf.Header.init(try input.takeStruct(std.elf.Elf64_Ehdr, endian), endian);
    const length = file.length(io) catch return;
    const ph_size: u16 = if (hdr.is_64) 56 else 32;
    if ((hdr.phnum != 0 and (hdr.phentsize != ph_size or
        hdr.phoff > length or @as(u64, hdr.phnum) * hdr.phentsize > length - hdr.phoff)) or
        (hdr.shnum != 0 and (hdr.shoff > length or @as(u64, hdr.shnum) * hdr.shentsize > length - hdr.shoff)))
        return diag.report(entry, explicit, mismatch);
    switch (hdr.machine) {
        .SPARC, .@"386", .MIPS, .ARM, .PPC, .PPC64, .X86_64 => {},
        else => return diag.unknown(entry, explicit, "unsupported machine type {d}", .{@backingInt(hdr.machine)}),
    }
    diag.last = "elf section '.stab' not found";
    var it = hdr.iterateProgramHeaders(&reader);
    switch (hdr.type) {
        .CORE => {},
        .REL, .EXEC, .DYN => {
            // crackelf only accepts separate page-aligned r-x and rw- loads.
            var text_segment = false;
            var data_segment = false;
            while (it.next() catch return diag.report(entry, explicit, mismatch)) |ph| {
                if (ph.type != .LOAD or ph.@"align" < 4096) continue;
                switch (@as(u32, @bitCast(ph.flags))) {
                    std.elf.PF_R | std.elf.PF_X => text_segment = true,
                    std.elf.PF_R | std.elf.PF_W => data_segment = true,
                    else => {},
                }
            }
            if (!text_segment) return diag.unknown(entry, explicit, "did not find text segment in elf binary", .{});
            if (!data_segment) return diag.unknown(entry, explicit, "did not find data segment in elf binary", .{});
            if (explicit) std.debug.print("{f}: not a core file\n", .{fmtString(entry.path)});
            return;
        },
        else => return diag.unknown(entry, explicit, "unknown file type {d}", .{@backingInt(hdr.type)}),
    }
    var command: [80]u8 = undefined;
    var text: Str = "<nil>";
    while (it.next() catch null) |ph| {
        if (ph.type != .NOTE or ph.offset > length or ph.filesz > length - ph.offset) continue;
        var pos = ph.offset;
        const end = pos + ph.filesz;
        // Linux NT_PRPSINFO stores the command summary after pr_fname.
        while (end - pos >= 12) {
            var header: [12]u8 = undefined;
            if ((file.readPositionalAll(io, &header, pos) catch break) != header.len) break;
            pos += 12;
            const namesz: u64 = std.mem.readInt(u32, header[0..4], hdr.endian);
            const descsz: u64 = std.mem.readInt(u32, header[4..8], hdr.endian);
            const tag = std.mem.readInt(u32, header[8..12], hdr.endian);
            const data = std.mem.alignForward(u64, namesz, 4);
            const stride = data + std.mem.alignForward(u64, descsz, 4);
            if (stride > end - pos) break;
            if (tag == 3 and namesz == 5 and (descsz == 136 or descsz == 124 or descsz == 128)) {
                var owner: [5]u8 = undefined;
                if ((file.readPositionalAll(io, &owner, pos) catch break) == owner.len and std.mem.eql(u8, &owner, "CORE\x00") and
                    (file.readPositionalAll(io, &command, pos + data + descsz - command.len) catch break) == command.len)
                {
                    text = std.mem.sliceTo(&command, 0);
                    break;
                }
            }
            pos += stride;
        }
    }
    try out.print("stack {f}\n\t# ", .{fmtString(entry.path)});
    try @import("calendar.zig").writeDate(io, null, entry.mtime, out);
    try out.print("\t# {s}\n", .{text});
}

pub fn run(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var diag: Diagnostics = .{ .last = if (builtin.link_libc) std.mem.span(strerror(0)) else if (builtin.os.tag == .linux) "Success" else "No error" };
    var args = argv;
    if (args.len != 0 and args[0].len > 1 and std.mem.startsWith(u8, args[0], "-")) {
        if (!std.mem.eql(u8, args[0], "--")) {
            std.debug.print("usage: core [dir | corefile]...\n", .{});
            return 1;
        }
        args = args[1..];
    }
    for (0..@max(1, args.len)) |i| {
        const path: Str = if (args.len == 0) env.get("COREDIR") orelse "." else args[i];
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            const base = std.mem.trimEnd(u8, path, "/");
            const cause = if (err == error.FileNotFound and base.len != path.len) blk: {
                const info = Io.Dir.cwd().statFile(io, base, .{}) catch break :blk metadata.pathError(io, base, err);
                break :blk if (info.kind != .directory) error.NotDir else err;
            } else metadata.pathError(io, path, err);
            diag.last = metadata.errorText(cause);
            std.debug.print("{f}: {s}\n", .{ fmtString(path), diag.last });
            continue;
        };
        if (st.kind != .directory) {
            if (st.kind == .file) try inspect(io, .{ .path = path, .mtime = st.mtime.toSeconds() }, true, out, &diag);
            continue;
        }
        var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
            diag.last = metadata.errorText(err);
            std.debug.print("open {f}: {s}\n", .{ fmtString(path), diag.last });
            continue;
        };
        defer dir.close(io);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            const info = dir.statFile(io, e.name, .{}) catch continue;
            if (info.kind == .file) try entries.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, e.name }), .mtime = info.mtime.toSeconds() });
        }
        std.mem.sort(Entry, entries.items, {}, Entry.newer);
        for (entries.items) |entry| try inspect(io, entry, false, out, &diag);
    }
    // The pinned Plan 9 command returns 1 even for a successful listing.
    return 1;
}
