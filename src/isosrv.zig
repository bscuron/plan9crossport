const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const server = @import("ramfs.zig");
const Disk = @import("diskfs.zig").Disk;
const Entry = server.ImageEntry;
const Sector = [2048]u8;
const Format = enum { iso9660, joliet, plan9, ridge, sierra };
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

// ISO file units are runs of logical blocks separated by fixed gaps.
// Reads can start or end anywhere inside a unit.
const Interleaved = struct {
    disk: Disk,
    start: u64,
    unit: u32,
    gap: u32,

    fn read(raw: *anyopaque, offset: u64, dst: []u8) !void {
        const f: *const Interleaved = @ptrCast(@alignCast(raw));
        var done: usize = 0;
        while (done < dst.len) {
            const pos = offset + done;
            const n = @min(dst.len - done, f.unit - pos % f.unit);
            try f.disk.read(f.start + pos + (pos / f.unit) * f.gap, dst[done..][0..n]);
            done += n;
        }
    }
};

const protocol = @import("lib9p.zig");
const Msg = @import("ninep.zig").Message;

// When no image was fixed with -f, an attach names a regular ISO file.
// Each connection owns its file handles and catalogues through the last
// clunk. Multiple roots may have identical on-disk qids.
const Mount = struct {
    arena: std.heap.ArenaAllocator,
    name: Str,
    tree: server.Image,
    state: server.ImageSession,

    fn open(host: *const Host, path: Str, limit: u32) !*Mount {
        if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        if (@import("builtin").os.tag == .windows) switch (std.fs.path.parsePathWindows(u8, path).kind) {
            .unc_absolute, .local_device, .root_local_device => return error.BadPathName,
            else => {},
        };
        const cwd = Io.Dir.cwd();
        if ((try cwd.statFile(host.io, path, .{ .follow_symlinks = false })).kind != .file) return error.NotPlainFile;
        const disk = try Disk.open(host.io, cwd, path);
        errdefer disk.close();
        if ((try disk.source.file.stat(host.io)).kind != .file) return error.NotPlainFile;
        const m = try host.a.create(Mount);
        errdefer host.a.destroy(m);
        m.arena = std.heap.ArenaAllocator.init(host.a);
        errdefer m.arena.deinit();
        const alloc = m.arena.allocator();
        m.name = try alloc.dupe(u8, path);
        var image = Image{ .disk = disk, .a = alloc };
        try image.index(host.options);
        m.tree = image.tree(host.a, host.debug);
        m.state = try server.ImageSession.init(&m.tree, limit);
        return m;
    }

    fn close(m: *Mount, a: Allocator) void {
        m.state.deinit();
        m.tree.disk.close();
        m.arena.deinit();
        a.destroy(m);
    }
};

const Host = struct {
    io: Io,
    a: Allocator,
    options: Options,
    debug: bool,

    fn session(host: *const Host, in: *Io.Reader, out: *Io.Writer) !void {
        var c = Connection{ .host = host };
        defer c.reset();
        try protocol.serve(host.io, in, out, .{ .debug_name = if (host.debug) "9660srv" else null }, &c, Connection.respond);
    }
};

const Connection = struct {
    host: *const Host,
    limit: u32 = protocol.max_frame,
    mounts: std.ArrayList(*Mount) = .empty,

    fn reset(c: *Connection) void {
        for (c.mounts.items) |m| m.close(c.host.a);
        c.mounts.deinit(c.host.a);
        c.mounts = .empty;
    }

    fn find(c: *Connection, fid: u32) ?usize {
        for (c.mounts.items, 0..) |m, i| if (m.state.contains(fid)) return i;
        return null;
    }

    fn reject(reason: Str) Msg {
        return .{ .kind = .Rerror, .ename = reason };
    }

    fn respond(c: *Connection, t: *const Msg, _: Io) !Msg {
        if (server.Image.isoRequestError(t.kind)) |reason| return reject(reason);
        switch (t.kind) {
            .Tversion => {
                c.reset();
                if (!std.mem.startsWith(u8, t.version, "9P2000")) return reject("unknown 9P version");
                if (t.msize < 24) return reject("message too small");
                c.limit = @min(t.msize, protocol.max_frame);
                return .{ .kind = .Rversion, .msize = c.limit, .version = "9P2000" };
            },
            .Tflush => return .{ .kind = .Rflush },
            .Tattach => {
                if (c.find(t.fid) != null) return reject("bad fid");
                if (t.aname.len == 0) return reject("no file system specified");
                for (c.mounts.items) |m| if (std.mem.eql(u8, t.aname, m.name)) return m.state.respond(t);
                try c.mounts.ensureUnusedCapacity(c.host.a, 1);
                const m = Mount.open(c.host, t.aname, c.limit) catch |err| switch (err) {
                    error.NotPlainFile => return reject("attach name not a plain file"),
                    error.AccessDenied, error.PermissionDenied, error.BadPathName, error.FileNotFound, error.NotDir => return reject("file does not exist"),
                    error.Canceled, error.OutOfMemory => return err,
                    else => return reject("unknown format"),
                };
                c.mounts.appendAssumeCapacity(m);
                return m.state.respond(t);
            },
            .Twalk => if (t.fid != t.newfid and c.find(t.newfid) != null) return reject("bad fid"),
            else => {},
        }
        const i = c.find(t.fid) orelse return reject("unassigned fid");
        const m = c.mounts.items[i];
        const response = try m.state.respond(t);
        if (m.state.empty()) c.mounts.swapRemove(i).close(c.host.a);
        return response;
    }
};

const Image = struct {
    disk: Disk,
    a: Allocator,
    format: Format = .iso9660,
    block: u16 = 2048,
    skip: u8 = 0,
    entries: std.ArrayList(Entry) = .empty,

    fn tree(self: *const Image, alloc: Allocator, debug: bool) server.Image {
        return .{ .allocator = alloc, .iso9660 = true, .disk = self.disk, .entries = self.entries.items, .fold = self.format != .plan9 and self.format != .ridge, .debug = debug };
    }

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
        if (r.len < 34 or r[32] == 0 or r[32] > r.len - 33) return error.BadRecord;
        const flags = if (self.format == .sierra) r[24] else r[25];
        if (flags & 0x80 != 0) return error.BadRecord;
        const directory = flags & 2 != 0;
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
        if (self.format != .sierra and (r[26] != 0 or r[27] != 0)) {
            if (directory or r[26] == 0 or r[1] != 0) return error.BadInterleave;
            const unit = @as(u32, r[26]) * self.block;
            const gap = @as(u32, r[27]) * self.block;
            if (size != 0 and off + size + (@as(u64, size - 1) / unit) * gap > self.disk.size) return error.ShortImage;
            const f = try self.a.create(Interleaved);
            f.* = .{ .disk = self.disk, .start = off, .unit = unit, .gap = gap };
            entry.reader = .{ .context = f, .read = Interleaved.read };
        }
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
            if (std.mem.eql(u8, buf[9..15], "CDROM\x01")) {
                if (buf[8] == 255) break;
                if (buf[8] != 1) continue;
                self.format = .sierra;
                self.block = std.mem.readInt(u16, buf[136..138], .little);
                if (self.block != 512 and self.block != 1024 and self.block != 2048) return error.BadBlockSize;
                root = try self.record(buf[180..214], 0, true);
                continue;
            }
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
    for (image.entries.items) |entry| if (entry.reader != null) return error.BadInterleave;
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
    if (args.len - i != @as(usize, @intFromBool(!stdio))) return error.Usage;
    if (path == null) {
        const host = Host{ .io = io, .a = a, .options = options, .debug = debug };
        if (stdio) {
            var buf: [protocol.max_frame]u8 = undefined;
            var input = Io.File.stdin().readerStreaming(io, &buf);
            try host.session(&input.interface, out);
        } else try @import("post9p.zig").serve(io, a, user, env, args[i], &host, Host.session);
        return 0;
    }
    const disk = try Disk.open(io, Io.Dir.cwd(), path.?);
    defer disk.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var image = Image{ .disk = disk, .a = arena.allocator() };
    try image.index(options);
    const host = image.tree(a, debug);
    try host.serve(user, env, if (stdio) null else args[i], out);
    return 0;
}

fn highSierraFixture(contents: *const [3]u8) [20 * 2048]u8 {
    var data: [20 * 2048]u8 = @splat(0);
    const pvd = data[16 * 2048 ..];
    @memcpy(pvd[8..15], "\x01CDROM\x01");
    @memcpy(pvd[2048 + 8 .. 2048 + 15], "\xffCDROM\x01");
    std.mem.writeInt(u16, pvd[136..138], 2048, .little);
    const root = pvd[180..214];
    root[0] = 34;
    root[2] = 18;
    root[11] = 8;
    root[24] = 2;
    root[32] = 1;
    const rec = data[18 * 2048 ..];
    rec[0] = 40;
    rec[2] = 19;
    rec[10] = 3;
    rec[32] = 6;
    @memcpy(rec[33..39], "TEST;1");
    @memcpy(data[19 * 2048 ..][0..3], contents);
    return data;
}

test "High Sierra descriptor and flag offsets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const data = highSierraFixture("xyz");
    var image = Image{ .a = arena.allocator(), .disk = Disk.memory(t.io, &data) };
    try image.index(.{});
    try t.expectEqual(2, image.entries.items.len);
    const e = image.entries.items[1];
    try t.expectEqualStrings("test", e.stat.name);
    try t.expectEqualStrings("sierra", e.stat.gid);
    try t.expectEqualStrings("xyz", data[@intCast(e.offset)..][0..@intCast(e.stat.length)]);
}

test "interleaved ISO partial reads span multiple gaps" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var data: [6 * 512]u8 = @splat('!');
    @memset(data[512..1024], 'a');
    @memset(data[1536..2048], 'b');
    @memset(data[2560..3072], 'c');
    var record_bytes: [34]u8 = @splat(0);
    record_bytes[0] = 34;
    record_bytes[2] = 1;
    record_bytes[11] = 6;
    record_bytes[26] = 1;
    record_bytes[27] = 1;
    record_bytes[32] = 1;
    record_bytes[33] = 'a';
    var image = Image{ .a = arena.allocator(), .disk = Disk.memory(t.io, &data), .block = 512 };
    const e = try image.record(&record_bytes, 0, false);
    var bytes: [516]u8 = undefined;
    try e.reader.?.read(e.reader.?.context, 510, &bytes);
    try t.expectEqualStrings("aa", bytes[0..2]);
    try t.expect(std.mem.allEqual(u8, bytes[2..514], 'b'));
    try t.expectEqualStrings("cc", bytes[514..]);
    image.disk.size -= 1;
    try t.expectError(error.ShortImage, image.record(&record_bytes, 0, false));
    record_bytes[26] = 0;
    try t.expectError(error.BadInterleave, image.record(&record_bytes, 0, false));
}

test "9660srv attach names isolate images and release them at last clunk or version" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const host = Host{ .io = io, .a = t.allocator, .options = .{}, .debug = false };
    var c = Connection{ .host = &host };
    defer c.reset();
    const version = Msg{ .kind = .Tversion, .version = "9P2000", .msize = 256 };
    try t.expectEqual(256, (try c.respond(&version, io)).msize);
    try t.expectEqualStrings("no file system specified", (try c.respond(&.{ .kind = .Tattach, .fid = 1 }, io)).ename);
    for ([_]Str{ "one", "two" }, 1..) |name, i| {
        const data = highSierraFixture(name[0..3]);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = &data });
        const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, name });
        defer t.allocator.free(path);
        const fid: u32 = @intCast(i);
        try t.expectEqual(.Rattach, (try c.respond(&.{ .kind = .Tattach, .fid = fid, .aname = path }, io)).kind);
        var walk = Msg{ .kind = .Twalk, .fid = fid, .newfid = fid + 10, .nwalk = 1 };
        walk.names[0] = "test";
        try t.expectEqual(.Rwalk, (try c.respond(&walk, io)).kind);
        try t.expectEqual(.Rclunk, (try c.respond(&.{ .kind = .Tclunk, .fid = fid }, io)).kind);
    }
    try t.expectEqual(2, c.mounts.items.len);
    try t.expectEqualStrings("bad fid", (try c.respond(&.{ .kind = .Twalk, .fid = 11, .newfid = 12 }, io)).ename);
    for ([_]Str{ "one", "two" }, 11..) |name, i| {
        const fid: u32 = @intCast(i);
        try t.expectEqual(.Ropen, (try c.respond(&.{ .kind = .Topen, .fid = fid }, io)).kind);
        try t.expectEqualStrings(name, (try c.respond(&.{ .kind = .Tread, .fid = fid, .count = 99 }, io)).data);
    }
    try t.expectEqual(.Rclunk, (try c.respond(&.{ .kind = .Tclunk, .fid = 11 }, io)).kind);
    try t.expectEqual(1, c.mounts.items.len);
    try t.expectEqual(.Rversion, (try c.respond(&version, io)).kind);
    try t.expectEqual(0, c.mounts.items.len);
}

test "9660srv enforces opens and preserves open fids through walks and refused removes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const data = highSierraFixture("xyz");
    var image = Image{ .a = arena.allocator(), .disk = Disk.memory(t.io, &data) };
    try image.index(.{});
    const tree = image.tree(t.allocator, false);
    var session = try server.ImageSession.init(&tree, 8192);
    defer session.deinit();
    _ = try session.respond(&.{ .kind = .Tattach, .fid = 1 });
    const Case = struct { Msg, []const u8 };
    for ([_]Case{
        .{ .{ .kind = .Tread, .count = 100 }, "file not opened for reading" },
        .{ .{ .kind = .Twrite }, "file not opened for writing" },
        .{ .{ .kind = .Topen, .mode = 64 }, "no removes" },
        .{ .{ .kind = .Topen }, "" },
        .{ .{ .kind = .Topen }, "open on open file" },
        .{ .{ .kind = .Tread, .offset = 1, .count = 100 }, "seek in directory not allowed" },
        .{ .{ .kind = .Tcreate }, "no creates" },
        .{ .{ .kind = .Twstat }, "no wstat" },
        .{ .{ .kind = .Tremove }, "no removes" },
        .{ .{ .kind = .Tstat }, "" },
    }) |case| {
        var request = case[0];
        request.fid = 1;
        const r = try session.respond(&request);
        try t.expectEqual(case[1].len != 0, r.kind == .Rerror);
        try t.expectEqualStrings(case[1], r.ename);
    }
    const dir = try session.respond(&.{ .kind = .Tread, .fid = 1, .count = 100 });
    try t.expect(dir.data.len > 0);
    try t.expectEqual(.Rwalk, (try session.respond(&.{ .kind = .Twalk, .fid = 1, .newfid = 2 })).kind);
    const end = try session.respond(&.{ .kind = .Tread, .fid = 2, .offset = dir.data.len, .count = 100 });
    try t.expectEqual(.Rread, end.kind);
    try t.expectEqual(0, end.data.len);
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 3, .nwalk = 1 };
    walk.names[0] = "test";
    try t.expectEqual(.Rwalk, (try session.respond(&walk)).kind);
    try t.expectEqualStrings("xyz", (try session.respond(&.{ .kind = .Tread, .fid = 3, .count = 3 })).data);
    try t.expectEqualStrings("open on open file", (try session.respond(&.{ .kind = .Topen, .fid = 3 })).ename);
    walk.newfid = 1;
    try t.expectEqual(.Rwalk, (try session.respond(&walk)).kind);
    try t.expectEqualStrings("walk in non-directory", (try session.respond(&walk)).ename);
    for (1..4) |fid| try t.expectEqual(.Rclunk, (try session.respond(&.{ .kind = .Tclunk, .fid = @intCast(fid) })).kind);
    try t.expect(session.empty());
    try t.expectEqualStrings("no removes", (try session.respond(&.{ .kind = .Tremove, .fid = 1 })).ename);
}
