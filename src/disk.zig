const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const proto = @import("proto.zig");
pub const Entry = proto.Entry;
pub const rdproto = proto.rdproto;

pub const Geometry = struct {
    cylinders: u64,
    heads: u32,
    sectors: u32,
    source: enum { partition, driver, guess },

    fn partition(buf: *const [512]u8, count: u64) ?Geometry {
        if (!std.mem.eql(u8, buf[510..], "\x55\xaa")) return null;
        var heads: u32 = 0;
        var sectors: u32 = 0;
        for (0..4) |i| {
            const entry = buf[446 + 16 * i ..];
            if (entry[4] == 0) continue;
            const h = @as(u32, entry[5]) + 1;
            const s = entry[6] & 63;
            if (s == 0 or (heads != 0 and (heads != h or sectors != s))) return null;
            heads = h;
            sectors = s;
        }
        if (heads == 0) return null;
        return .{ .cylinders = count / (heads * sectors), .heads = heads, .sectors = sectors, .source = .partition };
    }

    fn translated(g: Geometry, count: u64) Geometry {
        if (g.heads == 0 or g.sectors == 0 or g.cylinders == 0) return guess(count);
        if (g.cylinders < 1024) return g;
        if (g.heads == 15) return .{ .cylinders = g.cylinders / 17, .heads = 255, .sectors = g.sectors, .source = .driver };
        var m: u32 = 2;
        while (g.heads <= 255 / m) : (m *= 2) {
            if (g.cylinders / m < 1024) return .{ .cylinders = g.cylinders / m, .heads = g.heads * m, .sectors = g.sectors, .source = .driver };
        }
        return .{ .cylinders = count / (255 * 63), .heads = 255, .sectors = 63, .source = .driver };
    }

    fn guess(count: u64) Geometry {
        for ([_]u32{ 64, 64, 128, 255 }, [_]u32{ 32, 63, 63, 63 }) |h, s| {
            if (count <= 1024 * h * s or h == 255) return .{ .cylinders = count / (h * s), .heads = h, .sectors = s, .source = .guess };
        }
        unreachable;
    }
};

pub const Disk = struct {
    file: Io.File,
    read_only: bool,
    size: u64,
    width: usize,
    offset: u64 = 0,
    sector_size: u64 = 512,
    sectors: u64,
    geometry: Geometry,
    kind: enum { file, sd, floppy } = .file,

    pub fn close(self: Disk, io: Io) void {
        self.file.close(io);
    }

    fn control(self: *Disk, text: Str, part: Str) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var start: u64 = 0;
        var count: u64 = 0;
        var sector_size: u64 = 0;
        var geometry: Geometry = .{ .cylinders = 0, .heads = 0, .sectors = 0, .source = .driver };
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const key = words.next() orelse continue;
            const value = words.next() orelse continue;
            const number = std.fmt.parseInt(u64, words.next() orelse continue, 0) catch continue;
            if (std.mem.eql(u8, key, "geometry")) {
                sector_size = number;
                geometry.cylinders = std.fmt.parseInt(u64, words.next() orelse continue, 0) catch continue;
                geometry.heads = std.fmt.parseInt(u32, words.next() orelse continue, 0) catch continue;
                geometry.sectors = std.fmt.parseInt(u32, words.next() orelse continue, 0) catch continue;
            } else if (std.mem.eql(u8, key, "part") and std.mem.eql(u8, value, part)) {
                const end = std.fmt.parseInt(u64, words.next() orelse continue, 0) catch continue;
                start = number;
                count = end -| start;
            }
        }
        const size = std.math.mul(u64, count, sector_size) catch return;
        if (size == 0) return;
        self.kind = .sd;
        self.size = size;
        self.sectors = count;
        self.offset = start;
        self.sector_size = sector_size;
        self.geometry = geometry.translated(count);
    }
};

pub const Options = struct { read_only: bool = true, no_control: bool = false };

/// Opens a regular file or a Plan 9 device. The caller owns the returned file.
/// If writable access fails, the read_only field reports the fallback.
pub fn opendisk(io: Io, dir: Io.Dir, path: Str, options: Options) !Disk {
    var ro = options.read_only;
    const file = if (ro) try dir.openFile(io, path, .{}) else dir.openFile(io, path, .{ .mode = .read_write }) catch blk: {
        ro = true;
        break :blk try dir.openFile(io, path, .{});
    };
    errdefer file.close(io);
    const size = (try file.stat(io)).size;
    var disk = Disk{ .file = file, .read_only = ro, .size = size, .sectors = size / 512, .width = 0, .geometry = Geometry.guess(size / 512) };
    const part = std.fs.path.basename(path);
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const prefix = path[0 .. path.len - part.len];
    var block: [512]u8 = undefined;
    var raw = false;
    if (!options.no_control) {
        const floppy = part.len >= 7 and std.mem.endsWith(u8, part, "disk") and std.ascii.isDigit(part[part.len - 5]) and std.mem.eql(u8, part[part.len - 7 ..][0..2], "fd");
        const base = if (floppy) path[0 .. path.len - 4] else prefix;
        const ctl = try std.fmt.bufPrint(&name, "{s}ctl", .{base});
        var buf: [16384]u8 = undefined;
        if (dir.readFile(io, ctl, &buf)) |text| {
            if (floppy) disk.kind = .floppy else disk.control(text, part);
        } else |_| {}
        if (disk.kind == .sd) {
            const data = try std.fmt.bufPrint(&name, "{s}data", .{prefix});
            if (dir.openFile(io, data, .{})) |full| {
                defer full.close(io);
                raw = (full.readPositionalAll(io, &block, 0) catch 0) == 512 and std.mem.eql(u8, block[510..], "\x55\xaa");
            } else |_| {}
        }
    }
    if (raw or (file.readPositionalAll(io, &block, 0) catch 0) == 512) {
        if (Geometry.partition(&block, disk.sectors)) |g| disk.geometry = g;
    }
    disk.width = std.fmt.count("{d}", .{disk.size});
    return disk;
}

test "opendisk uses consistent MBR geometry, controller translation or fallback" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var block: [512]u8 = @splat(0);
    block[510..].* = "\x55\xaa".*;
    block[450] = 1;
    block[451] = 254;
    block[452] = 0xff;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data", .data = &block });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ctl", .data = "geometry 200000 4096 2048 16 63\npart fs 128 100128\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "fs", .data = "" });
    {
        const disk = try opendisk(t.io, tmp.dir, "fs", .{});
        defer disk.close(t.io);
        try t.expectEqual(.partition, disk.geometry.source);
        try t.expectEqual(255, disk.geometry.heads);
        try t.expectEqual(63, disk.geometry.sectors);
        try t.expectEqual(409600000, disk.size);
        try t.expectEqual(128, disk.offset);
        try t.expectEqual(9, disk.width);
    }
    block[466] = 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data", .data = &block });
    const disk = try opendisk(t.io, tmp.dir, "fs", .{});
    defer disk.close(t.io);
    try t.expectEqual(.driver, disk.geometry.source);
    try t.expectEqual(64, disk.geometry.heads);
    const plain = try opendisk(t.io, tmp.dir, "data", .{ .no_control = true, .read_only = false });
    defer plain.close(t.io);
    try t.expectEqual(.guess, plain.geometry.source);
    try t.expect(!plain.read_only);
}
