const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const metadata = @import("metadata.zig");
const Entry = struct {
    path: Str,
    mtime: i64,

    fn newer(_: void, a: Entry, b: Entry) bool {
        return a.mtime > b.mtime;
    }
};

fn report(path: Str, message: Str, explicit: bool) void {
    if (explicit) std.debug.print("{s}: {s}\n", .{ path, message });
}

fn inspect(io: Io, entry: Entry, explicit: bool, out: *Io.Writer) !void {
    const file = Io.Dir.cwd().openFile(io, entry.path, .{}) catch |err| return report(entry.path, metadata.errorText(err), explicit);
    defer file.close(io);
    var buf: [512]u8 = undefined;
    var reader = file.reader(io, &buf);
    const hdr = std.elf.Header.read(&reader.interface) catch return report(entry.path, "unknown file type: magic doesn't match", explicit);
    if (hdr.type != .CORE) return report(entry.path, "not a core file", explicit);
    const size: u64 = if (hdr.is_64) 56 else 32;
    const length = file.length(io) catch return;
    if (hdr.phoff > length or hdr.phnum > (length - hdr.phoff) / size) return report(entry.path, "invalid ELF header", explicit);
    var command: [80]u8 = undefined;
    var text: Str = "<nil>";
    var it = hdr.iterateProgramHeaders(&reader);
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
    try out.print("stack {s}\n\t# ", .{entry.path});
    try @import("calendar.zig").writeDate(io, null, entry.mtime, out);
    try out.print("\t# {s}\n", .{text});
}

pub fn run(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    if (args.len != 0 and std.mem.startsWith(u8, args[0], "-")) {
        if (!std.mem.eql(u8, args[0], "--")) {
            std.debug.print("usage: core [dir | corefile]...\n", .{});
            return 1;
        }
        args = args[1..];
    }
    for (0..@max(1, args.len)) |i| {
        const path: Str = if (args.len == 0) env.get("COREDIR") orelse "." else args[i];
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            report(path, metadata.errorText(err), true);
            continue;
        };
        if (st.kind != .directory) {
            if (st.kind == .file) try inspect(io, .{ .path = path, .mtime = st.mtime.toSeconds() }, true, out);
            continue;
        }
        var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
            std.debug.print("open {s}: {s}\n", .{ path, metadata.errorText(err) });
            continue;
        };
        defer dir.close(io);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            const info = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            if (info.kind == .file) try entries.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, e.name }), .mtime = info.mtime.toSeconds() });
        }
        std.mem.sort(Entry, entries.items, {}, Entry.newer);
        for (entries.items) |entry| try inspect(io, entry, false, out);
    }
    // The pinned Plan 9 command returns 1 even for a successful listing.
    return 1;
}
