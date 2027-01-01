// Configuration sectors end immediately before the partition headers.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const fs = @import("fossil.zig");
const va = @import("ventiarena.zig");
pub const fossil = Sector(fs.config_magic, fs.config_offset, 1024);
pub const venti = Sector("venti config\n", va.blank - 8192, 8192);

fn Sector(comptime magic: Str, comptime offset: u64, comptime size: usize) type {
    return struct {
        fn read(io: Io, f: Io.File, buf: *[size]u8) !Str {
            if (try f.readPositionalAll(io, buf, offset) != size) return error.ShortRead;
            return decode(buf);
        }
        fn decode(buf: *[size]u8) !Str {
            if (!std.mem.startsWith(u8, buf, magic)) return error.BadConfigHeader;
            return if (size == 1024) std.mem.trimEnd(u8, buf[magic.len..], "\x00") else std.mem.sliceTo(buf[magic.len..], 0);
        }
        pub fn run(io: Io, argv: Args, out: *Io.Writer) !u8 {
            var args = argv;
            const write = args.len != 0 and std.mem.eql(u8, args[0], "-w");
            if (write) args = args[1..];
            if (args.len != 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
            if (args.len != 1 and !(write and args.len == 2)) return error.Usage;
            const f = if (write)
                try @import("fileio.zig").openLockedNoFollow(io, .cwd(), args[0], true)
            else
                try Io.Dir.cwd().openFile(io, args[0], .{});
            defer f.close(io);
            const stat = try f.stat(io);
            if (stat.kind != .file) return error.RegularFileRequired;
            if (stat.size < offset + size) return error.DiskTooSmall;
            var buf: [size + 1]u8 = @splat(0);
            if (write) {
                const source = if (args.len == 2) try Io.Dir.cwd().openFile(io, args[1], .{}) else Io.File.stdin();
                defer if (args.len == 2) source.close(io);
                var input: [1024]u8 = undefined;
                var r = source.readerStreaming(io, &input);
                @memcpy(buf[0..magic.len], magic);
                const n = try r.interface.readSliceShort(buf[magic.len..]);
                if (n + magic.len > size) return error.ConfigTooLong;
                try f.writePositionalAll(io, buf[0..size], offset);
                try f.sync(io);
            } else try out.writeAll(try read(io, f, buf[0..size]));
            return 0;
        }
    };
}

const Selector = @import("ventipart.zig").Selector;
const Disk = @import("diskfs.zig").Disk;

// ifile.c uses the length of the selected partition, not the backing
// disk. An ordinary file retains embedded NULs and the final partial line.
fn readConfig(disk: Disk, buf: *[8192]u8) !Str {
    if (disk.size > va.blank) {
        try disk.read(va.blank - buf.len, buf);
        return venti.decode(buf);
    }
    if (disk.size > buf.len) return error.ConfigTooLong;
    const bytes = buf[0..@intCast(disk.size)];
    try disk.read(0, bytes);
    return bytes;
}

pub fn ventiConfig(io: Io, a: std.mem.Allocator, path: Str) ![]u8 {
    const disk = try @import("ventipart.zig").open(io, path);
    defer disk.close();
    var buf: [8192]u8 = undefined;
    return a.dupe(u8, try readConfig(disk, &buf));
}

pub fn readifile(io: Io, program: Str, argv: Args, out: *Io.Writer) !u8 {
    const end = argv.len != 0 and std.mem.eql(u8, argv[0], "--");
    const args = if (end) argv[1..] else argv;
    if (args.len != 1 or (!end and args[0].len > 1 and args[0][0] == '-')) {
        std.debug.print("usage: readifile file\n", .{});
        return 1;
    }
    const path = args[0];
    const sel = Selector.parse(path) catch {
        std.debug.print("{s}: readifile {s}: cannot parse name {s}\n", .{ program, path, path });
        return 1;
    };
    const disk = Disk.open(io, .cwd(), sel.file) catch |err| {
        const msg = @import("metadata.zig").errorText(err);
        for (0..2) |_| std.debug.print("can't open partition='{s}': {s}\n", .{ sel.file, msg });
        std.debug.print("{s}: readifile {s}: can't open partition='{s}': {s}\n", .{ program, path, sel.file, msg });
        return 1;
    };
    defer disk.close();
    var buf: [8192]u8 = undefined;
    const view = sel.view(disk) catch |err| {
        std.debug.print("{s}: readifile {s}: ", .{ program, path });
        switch (err) {
            error.NoSubpartition => std.debug.print("cannot find subpartition {s}\n", .{sel.name.?}),
            error.EmptyPartition => std.debug.print("can't determine size of partition {s}\n", .{sel.file}),
            else => std.debug.print("partition '{s}': bounds out of range (max {d})\n", .{ path, disk.size }),
        }
        return 1;
    };
    const data = readConfig(view, &buf) catch |err| {
        std.debug.print("{s}: readifile {s}: ", .{ program, path });
        switch (err) {
            error.ConfigTooLong => std.debug.print("config file is too large\n", .{}),
            error.BadConfigHeader => std.debug.print("bad venti config magic in {s}\n", .{path}),
            else => std.debug.print("can't read {s}: {s}\n", .{ path, @import("metadata.zig").errorText(err) }),
        }
        return 1;
    };
    try out.writeAll(data);
    return 0;
}

// ifileline only returns complete lines. A NUL ends the C string for the
// current directive but the next read still starts after its newline.
pub const Config = struct {
    remaining: Str,
    seen: std.EnumSet(Key) = .empty,
    const Key = enum { arenas, isect, bloom, index, mem, bcmem, icmem, queuewrites, httpaddr, webroot, addr };
    const Entry = struct { key: Key, arg: Str = "", size: u64 = 0 };

    pub fn next(c: *Config) !?Entry {
        while (std.mem.cutScalar(u8, c.remaining, '\n')) |parts| {
            c.remaining = parts[1];
            const line = std.mem.sliceTo(std.mem.sliceTo(parts[0], 0), '#');
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const key = words.next() orelse continue;
            if (std.mem.eql(u8, key, "mgr")) continue;
            var entry = Entry{ .key = std.meta.stringToEnum(Key, key) orelse return error.BadConfig };
            if (entry.key != .queuewrites) entry.arg = words.next() orelse return error.BadConfig;
            if (words.next() != null) return error.BadConfig;
            if (c.seen.contains(entry.key)) return error.BadConfig;
            switch (entry.key) {
                .isect, .arenas, .queuewrites => return entry,
                .index => _ = try @import("ventiindex.zig").name(entry.arg),
                .mem, .icmem, .bcmem => {
                    entry.size = try va.units(entry.arg);
                    // config.c tests the prior cache size for nonzero.
                    if (entry.key != .mem and entry.size == 0) return entry;
                },
                else => {},
            }
            c.seen.insert(entry.key);
            return entry;
        }
        return null;
    }
};

test "Venti config strips comments and ignores incomplete directives" {
    const t = std.testing;
    var c = Config{ .remaining = " # comment\r\nmgr a b c\n\tarenas disk#note\naddr x\x00y\nqueuewrites#on\nqueuewrites\nbcmem 0\nbcmem 4K\nindex missing" };
    try t.expectEqualStrings("disk", (try c.next()).?.arg);
    try t.expectEqualStrings("x", (try c.next()).?.arg);
    for (0..2) |_| try t.expect((try c.next()).?.key == .queuewrites);
    try t.expectEqual(0, (try c.next()).?.size);
    try t.expectEqual(4096, (try c.next()).?.size);
    try t.expect(try c.next() == null);
    for ([_]Str{ "index a\nindex b\n", "mem 0\nmem 0\n", "addr x\naddr y\n", "arenas a\nqueuewrites extra\n", "isect a\nunknown x\n" }) |bad| {
        c = .{ .remaining = bad };
        _ = try c.next();
        try t.expectError(error.BadConfig, c.next());
    }
}
