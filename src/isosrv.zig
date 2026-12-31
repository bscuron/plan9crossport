const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const server = @import("ramfs.zig");
const Disk = @import("diskfs.zig").Disk;
const Entry = server.ImageEntry;
const Sector = [2048]u8;
const Format = enum { iso9660, joliet, plan9, ridge };
const Options = struct { plan9: bool = true, joliet: bool = true, rock: bool = true, lengths: bool = false };

fn number(p: Str) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

// Like 9660srv, interpret local recording times as UTC.
fn stamp(p: Str) u32 {
    const epoch = std.time.epoch;
    const year = 1900 + @as(u16, p[0]);
    if (year < 1970 or p[1] < 1 or p[1] > 12 or p[2] == 0 or p[2] > epoch.getDaysInMonth(year, @fromBackingInt(@intCast(p[1]))) or p[3] > 23 or p[4] > 59 or p[5] > 59) return 0;
    var days: u64 = p[2] - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..p[1]) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    return @truncate(((days * 24 + p[3]) * 60 + p[4]) * 60 + p[5]);
}

fn counted(a: Allocator, p: *Str) !Str {
    if (p.len == 0 or p.*[0] >= p.len) return error.BadExtension;
    const n: usize = p.*[0];
    defer p.* = p.*[1 + n ..];
    return a.dupe(u8, p.*[1..][0..@min(n, 27)]);
}

const Image = struct {
    disk: Disk,
    a: Allocator,
    format: Format = .iso9660,
    block: u16 = 2048,
    skip: u8 = 0,
    entries: std.ArrayList(Entry) = .empty,

    fn load(self: *Image, off: u64, buf: []u8) !void {
        try self.disk.read(off, buf);
    }

    fn extensions(self: *Image, entry: *Entry, area: Str, detect: bool) !void {
        var s = area;
        var name: std.ArrayList(u8) = .empty;
        var continuation: Sector = undefined;
        var hops: u8 = 0;
        while (s.len >= 4) {
            const n = s[2];
            if (n < 4 or n > s.len) break;
            const field = s[0..n];
            s = s[n..];
            if (field[3] != 1) continue;
            const tag = field[0..2];
            if (std.mem.eql(u8, tag, "ST")) break;
            if (std.mem.eql(u8, tag, "CE") and n >= 28) {
                const len = number(field[20..]);
                if (len > continuation.len or hops >= 8) return error.BadExtension;
                hops += 1;
                try self.load(@as(u64, number(field[4..])) * self.block + number(field[12..]), continuation[0..len]);
                s = continuation[0..len];
            } else if (detect) {
                if (std.mem.eql(u8, tag, "RR") or (std.mem.eql(u8, tag, "ER") and n >= 18 and std.mem.eql(u8, field[8..18], "RRIP_1991A"))) self.format = .ridge;
            } else if (std.mem.eql(u8, tag, "PX") and n >= 12) {
                entry.stat.mode = (entry.stat.mode & 0x80000000) | (number(field[4..]) & 0o777);
            } else if (std.mem.eql(u8, tag, "NM") and n >= 5 and field[4] <= 1) {
                if (name.items.len + field.len > 4096) return error.NameTooLong;
                try name.appendSlice(self.a, field[5..]);
            }
        }
        if (name.items.len > 0) entry.stat.name = name.items;
    }

    fn record(self: *Image, r: Str, parent: usize, root: bool) !Entry {
        if (r.len < 34 or r[32] == 0 or r[32] > r.len - 33 or r[26] != 0 or r[27] != 0 or r[25] & 0x80 != 0) return error.BadRecord;
        const directory = r[25] & 2 != 0;
        const date = stamp(r[18..]);
        const lba = number(r[2..]);
        const size = number(r[10..]);
        const off = (@as(u64, lba) + r[1]) * self.block;
        if (size != 0 and off + size > self.disk.size) return error.ShortImage;
        var entry = Entry{ .parent = parent, .offset = off, .stat = .{
            .qid = .{ .path = lba, .kind = if (directory) 0x80 else 0 },
            .name = ".",
            .uid = "cdrom",
            .gid = @tagName(self.format),
            .mode = if (directory) 0x8000016d else 0o444,
            .atime = date,
            .mtime = date,
            .length = size,
        } };
        if (root) {
            if (!directory or size < 34) return error.BadRecord;
            return entry;
        }
        const raw = r[33..][0..r[32]];
        var name: []u8 = undefined;
        if (self.format == .joliet) {
            if (raw.len % 2 != 0) return error.BadRecord;
            var words: [128]u16 = undefined;
            for (words[0 .. raw.len / 2], 0..) |*w, i| w.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, raw[i * 2 ..][0..2], .big));
            name = try std.unicode.utf16LeToUtf8Alloc(self.a, words[0 .. raw.len / 2]);
        } else name = try std.ascii.allocLowerString(self.a, raw);
        if (!directory and self.format != .plan9) {
            if (std.mem.indexOfScalar(u8, name, ';')) |i| {
                entry.stat.qid.version = std.fmt.parseInt(u32, name[i + 1 ..], 10) catch 0;
                name = name[0..i];
            }
            if (name.len != 0 and name[name.len - 1] == '.') name = name[0 .. name.len - 1];
        }
        entry.stat.name = name;
        const base = 34 + raw.len - (raw.len % 2);
        if (base < r.len) {
            var area = r[base..];
            if (self.format == .plan9) {
                const alternate = try counted(self.a, &area);
                if (alternate.len != 0) entry.stat.name = alternate;
                entry.stat.uid = try counted(self.a, &area);
                entry.stat.gid = try counted(self.a, &area);
                const pad = (r.len - area.len) % 2;
                if (area.len < 4 + pad) return error.BadExtension;
                entry.stat.mode = (number(area[pad..]) & 0x7fffffff) | (entry.stat.mode & 0x80000000);
            } else if (self.format == .ridge and area.len >= self.skip) try self.extensions(&entry, area[self.skip..], false);
        }
        if (entry.stat.name.len == 0 or std.mem.indexOfAny(u8, entry.stat.name, "/\x00") != null) return error.BadName;
        return entry;
    }

    fn index(self: *Image, options: Options) !void {
        var buf: Sector = undefined;
        var root: ?Entry = null;
        for (16..116) |i| {
            try self.load(i * 2048, &buf);
            if (!std.mem.eql(u8, buf[1..7], "CD001\x01")) continue;
            if (buf[0] == 255) break;
            if (buf[0] == 1) {
                self.format = if (options.plan9 and std.mem.eql(u8, buf[8..14], "PLAN 9")) .plan9 else .iso9660;
            } else if (buf[0] == 2 and options.joliet and self.format != .plan9 and std.mem.eql(u8, buf[88..90], "%/") and std.mem.indexOfScalar(u8, "@CE", buf[90]) != null) {
                self.format = .joliet;
            } else continue;
            self.block = std.mem.readInt(u16, buf[128..130], .little);
            if (self.block != 512 and self.block != 1024 and self.block != 2048) return error.BadBlockSize;
            root = try self.record(buf[156..190], 0, true);
        }
        try self.entries.append(self.a, root orelse return error.UnknownFormat);
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            const dir = self.entries.items[i];
            if (dir.stat.qid.kind == 0) continue;
            if (!options.lengths) self.entries.items[i].stat.length = 0;
            var pos: u64 = 0;
            while (pos < dir.stat.length) {
                const off = dir.offset + pos;
                if ((try seen.getOrPut(self.a, off)).found_existing) return error.OverlappingDirectory;
                const n = @min(buf.len, dir.stat.length - pos);
                try self.load(off, buf[0..n]);
                var rest = buf[0..n];
                while (rest.len > 0 and rest[0] != 0) {
                    if (rest[0] < 34 or rest[0] > rest.len) return error.BadRecord;
                    const rec = rest[0..rest[0]];
                    rest = rest[rec.len..];
                    if (rec[32] == 1 and rec[33] <= 1) {
                        if (i == 0 and rec[33] == 0 and options.rock and self.format == .iso9660 and rec.len >= 41 and std.mem.eql(u8, rec[34..40], "SP\x07\x01\xbe\xef")) {
                            self.skip = rec[40];
                            try self.extensions(&self.entries.items[0], rec[34..], true);
                            self.entries.items[0].stat.gid = @tagName(self.format);
                        }
                        continue;
                    }
                    try self.entries.append(self.a, try self.record(rec, i, false));
                }
                pos += n;
            }
        }
    }
};

/// Retain directory sizes for hybrid Fossil layout checks. The caller
/// owns the arena backing this catalogue and all names.
pub fn plan9Entries(a: Allocator, disk: Disk) ![]Entry {
    var image = Image{ .disk = disk, .a = a };
    try image.index(.{ .joliet = false, .rock = false, .lengths = true });
    if (image.format != .plan9 or image.block != 2048) return error.NotPlan9Iso;
    return image.entries.items;
}

pub fn run(io: Io, a: Allocator, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var options: Options = .{};
    var path: ?Str = null;
    var stdio = false;
    var debug = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') break;
        for (arg[1..], 2..) |flag, j| switch (flag) {
            's' => stdio = true,
            'v' => debug = true,
            'J' => options.joliet = false,
            '9' => options.plan9 = false,
            'r' => options.rock = false,
            'f' => {
                if (j < arg.len) path = arg[j..] else {
                    i += 1;
                    if (i >= args.len) return error.Usage;
                    path = args[i];
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (path == null or args.len - i != @as(usize, @intFromBool(!stdio))) return error.Usage;
    const disk = try Disk.open(io, Io.Dir.cwd(), path.?);
    defer disk.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var image = Image{ .disk = disk, .a = arena.allocator() };
    try image.index(options);
    const host = server.Image{ .allocator = a, .disk = disk, .entries = image.entries.items, .fold = image.format != .plan9 and image.format != .ridge, .debug = debug };
    try host.serve(user, env, if (stdio) null else args[i], out);
    return 0;
}
