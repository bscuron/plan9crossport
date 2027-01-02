// Venti partition selectors from venti/srv/part.c.
const std = @import("std");
const Disk = @import("diskfs.zig").Disk;
const number = @import("strtol.zig").number;
const Str = []const u8;

fn quantity(text: *Str) !u64 {
    if (text.len == 0 or !std.ascii.isDigit(text.*[0])) return error.BadPartition;
    const n = number(text.*, false);
    text.* = n.rest;
    if (n.rest.len == 0) return n.value;
    const shift: u6 = switch (std.ascii.toLower(n.rest[0])) {
        'k' => 10,
        'm' => 20,
        'g' => 30,
        't' => 40,
        else => return n.value,
    };
    text.* = n.rest[1..];
    return std.math.shlExact(u64, n.value, shift) catch error.BadPartition;
}

pub const Selector = struct {
    file: Str,
    name: ?Str = null,
    lo: u64 = 0,
    hi: u64 = 0,

    pub fn parse(path: Str) !Selector {
        const colon = std.mem.lastIndexOfScalar(u8, path, ':') orelse return .{ .file = path };
        // A Windows drive prefix is part of the file name.
        if (@import("builtin").os.tag == .windows and (colon == 1 or (colon == 5 and std.mem.startsWith(u8, path, "\\\\?\\")))) return .{ .file = path };
        var sel = Selector{ .file = path[0..colon] };
        var tail = path[colon + 1 ..];
        if (tail.len == 0) return error.BadPartition;
        if (std.ascii.isAlphabetic(tail[0])) {
            sel.name = tail;
            return sel;
        }
        if (tail[0] != '-') sel.lo = try quantity(&tail);
        if (std.mem.startsWith(u8, tail, "-")) tail = tail[1..];
        if (tail.len != 0) sel.hi = try quantity(&tail);
        if (tail.len != 0) return error.BadPartition;
        return sel;
    }

    pub fn view(s: Selector, disk: Disk) !Disk {
        if (disk.size == 0) return error.EmptyPartition;
        if (s.name) |name| return named(disk, name) orelse error.NoSubpartition;
        const end = if (s.hi == 0) disk.size else s.hi;
        if (s.lo >= end) return error.PastEnd;
        return disk.part(s.lo, end - s.lo);
    }
};

// Transfer the single file handle to the bounded view. Arena metadata
// stays relative to that view while positional I/O uses absolute offsets.
pub fn open(io: std.Io, path: Str) !Disk {
    const selector = try Selector.parse(path);
    const backing = try Disk.open(io, .cwd(), selector.file);
    errdefer backing.close();
    var selected = try selector.view(backing);
    selected.owned = true;
    return selected;
}

// Lock the backing regular file first so the partition table cannot change
// between resolving a name and modifying its contents. The returned view
// owns that handle, including when nested inside a Plan 9 MBR partition.
pub fn lockedAt(io: std.Io, dir: std.Io.Dir, path: Str, writable: bool) !Disk {
    const selector = try Selector.parse(path);
    const file = try @import("fileio.zig").openLockedNoFollow(io, dir, selector.file, writable);
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.ExpectedRegularFile;
    var view = try selector.view(.{ .io = io, .source = .{ .file = file }, .size = stat.size });
    view.owned = true;
    return view;
}

pub fn locked(io: std.Io, path: Str, writable: bool) !Disk {
    return lockedAt(io, .cwd(), path, writable);
}

// All offsets in arena and index metadata are partition-relative.
pub fn write(disk: Disk, bytes: Str, offset: u64) !void {
    if (offset > disk.size or bytes.len > disk.size - offset) return error.PastEnd;
    try disk.source.file.writePositionalAll(disk.io, bytes, disk.offset + offset);
}

fn plan9(disk: Disk, name: Str) ?Disk {
    var sector: [512]u8 = undefined;
    disk.read(512, &sector) catch return null;
    if (!std.mem.startsWith(u8, &sector, "part ")) return null;
    var lines = std.mem.tokenizeScalar(u8, std.mem.sliceTo(sector[0..511], 0), '\n');
    for (0..40) |_| {
        var fields = std.mem.tokenizeScalar(u8, lines.next() orelse break, ' ');
        if (!std.mem.eql(u8, fields.next() orelse break, "part")) break;
        const label = fields.next() orelse break;
        const start = fields.next() orelse break;
        const end = fields.next() orelse break;
        if (!std.mem.eql(u8, label, name)) continue;
        const begin = number(start, true);
        const finish = number(end, true);
        if (begin.rest.len != 0 or finish.rest.len != 0) return null;
        const lo = begin.value;
        const hi = finish.value;
        if (lo >= hi or hi > disk.size / 512) return null;
        return disk.part(lo * 512, (hi - lo) * 512) catch null;
    }
    return null;
}

fn named(disk: Disk, name: Str) ?Disk {
    if (plan9(disk, name)) |p| return p;
    var mbr: [512]u8 = undefined;
    disk.read(0, &mbr) catch return null;
    if (mbr[510] != 0x55 or mbr[511] != 0xaa) return null;
    for (0..4) |i| {
        const entry = mbr[446 + 16 * i ..][0..16];
        if (entry[4] != '9') continue;
        const start: u64 = std.mem.readInt(u32, entry[8..12], .little);
        const size: u64 = std.mem.readInt(u32, entry[12..16], .little);
        const partition = disk.part(start * 512, size * 512) catch continue;
        if (plan9(partition, name)) |p| return p;
    }
    return null;
}

test "Venti bounds partition reads and checks unit overflow" {
    const t = std.testing;
    var bytes: [8192]u8 = undefined;
    const disk = Disk.memory(t.io, &bytes);
    const slice = try (try Selector.parse("file:01000-0x2k")).view(disk);
    try t.expectEqual(512, slice.offset);
    try t.expectEqual(1536, slice.size);
    try t.expectError(error.PastEnd, (try Selector.parse("file:8k-1k")).view(disk));
    try t.expectError(error.BadPartition, Selector.parse("file:18446744073709551615t"));
}

test "locked Venti writes use both MBR and Plan 9 offsets and reject overruns" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var image: [16 * 512]u8 = @splat(0);
    image[510..512].* = .{ 0x55, 0xaa };
    image[446 + 4] = 0x39;
    std.mem.writeInt(u32, image[454..458], 4, .little);
    std.mem.writeInt(u32, image[458..462], 10, .little);
    const table = "part data 2 6\npart invalid 0xZZ 4\n";
    @memcpy(image[5 * 512 ..][0..table.len], table);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "image", .data = &image });
    try t.expectError(error.NoSubpartition, lockedAt(t.io, tmp.dir, "image:invalid", true));

    const part = try lockedAt(t.io, tmp.dir, "image:data", true);
    defer part.close();
    try t.expectEqual(6 * 512, part.offset);
    try t.expectEqual(4 * 512, part.size);
    try write(part, "head", 0);
    try write(part, "tail", part.size - 4);
    try t.expectError(error.PastEnd, write(part, "long", part.size - 3));
    try t.expectError(error.PastEnd, write(part, "overflow", std.math.maxInt(u64)));
    @memcpy(image[6 * 512 ..][0..4], "head");
    @memcpy(image[10 * 512 - 4 ..][0..4], "tail");
    var result: [image.len]u8 = undefined;
    try t.expectEqual(image.len, try part.source.file.readPositionalAll(t.io, &result, 0));
    try t.expectEqualSlices(u8, &image, &result);
}

// initpart prints open failures twice before the command adds its context.
// Lookup the backing size for diagnostics only, never to authorize writes.
pub fn report(io: std.Io, program: Str, action: Str, path: Str, err: anyerror) u8 {
    const sel = Selector.parse(path) catch {
        std.debug.print("{s}: {s} {s}: cannot parse name {s}\n", .{ program, action, path, path });
        return 1;
    };
    const message = @import("metadata.zig").errorText(err);
    const open_error = switch (err) {
        error.EmptyPartition, error.NoSubpartition, error.PastEnd, error.ConfigTooLong, error.BadConfigHeader, error.ShortRead => false,
        else => true,
    };
    if (open_error) {
        for (0..2) |_| std.debug.print("can't open partition='{s}': {s}\n", .{ sel.file, message });
    }
    std.debug.print("{s}: {s} {s}: ", .{ program, action, path });
    switch (err) {
        error.EmptyPartition => std.debug.print("can't determine size of partition {s}\n", .{sel.file}),
        error.NoSubpartition => std.debug.print("cannot find subpartition {s}\n", .{sel.name.?}),
        error.PastEnd => {
            const info = std.Io.Dir.cwd().statFile(io, sel.file, .{}) catch {
                std.debug.print("partition '{s}': bounds out of range\n", .{path});
                return 1;
            };
            std.debug.print("partition '{s}': bounds out of range (max {d})\n", .{ path, info.size });
        },
        error.ConfigTooLong => std.debug.print("config file is too large\n", .{}),
        error.BadConfigHeader => std.debug.print("bad venti config magic in {s}\n", .{path}),
        error.ShortRead => std.debug.print("can't read {s}: {s}\n", .{ path, message }),
        else => std.debug.print("can't open partition='{s}': {s}\n", .{ sel.file, message }),
    }
    return 1;
}
