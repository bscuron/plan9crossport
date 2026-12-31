// Linux FUSE 7.23 bridge. Each looked-up inode retains an unopened 9P fid.
// Open handles use independent clones so they survive FORGET and unlink.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const client = @import("client.zig");
const Host = @import("builtin").os.tag;
const endian = @import("builtin").cpu.arch.endian();
const linux = std.os.linux;
const max = 128 * 1024;
fn get(comptime T: type, s: Str, pos: usize) !T {
    if (pos > s.len or s.len - pos < @sizeOf(T)) return error.Invalid;
    return std.mem.readInt(T, s[pos..][0..@sizeOf(T)], endian);
}
fn put(out: *Io.Writer, comptime T: type, value: T) !void {
    try out.writeInt(T, value, endian);
}
fn name(data: Str) !Str {
    const n = std.mem.findScalar(u8, data, 0) orelse return error.Invalid;
    if (n == 0 or n > 255 or std.mem.findScalar(u8, data[0..n], '/') != null) return error.Invalid;
    return data[0..n];
}
const Node = struct { refs: u64 = 1, qid: u64, directory: bool };
const Handle = struct { unit: u32, dir: ?std.ArrayList(u8) = null };
// lib9 nulldir: Twstat leaves all-ones numeric fields and empty strings
// unchanged. Sending just this stat requests a sync.
const unchanged = p.Stat{
    .kind = 0xffff,
    .dev = 0xffffffff,
    .qid = .{ .kind = 0xff, .version = 0xffffffff, .path = std.math.maxInt(u64) },
    .mode = 0xffffffff,
    .atime = 0xffffffff,
    .mtime = 0xffffffff,
    .length = std.math.maxInt(u64),
};
const Bridge = struct {
    io: Io,
    a: Alloc,
    c: *client.Client,
    nodes: std.AutoHashMapUnmanaged(u32, Node) = .empty,
    handles: std.AutoHashMapUnmanaged(u32, Handle) = .empty,
    seq: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    seconds: u64 = 1,
    nanos: u32 = 0,
    fn deinit(b: *Bridge) void {
        var it = b.handles.valueIterator();
        while (it.next()) |h| if (h.dir) |*dir| dir.deinit(b.a);
        b.handles.deinit(b.a);
        b.nodes.deinit(b.a);
    }
    fn call(b: *Bridge, m: p.Message) !p.Message {
        const r = try b.c.exchange(m);
        if (r.kind == .Rerror) {
            if (std.mem.find(u8, r.ename, "permission") != null) return error.Denied;
            if (std.mem.find(u8, r.ename, "not found") != null or std.mem.find(u8, r.ename, "does not exist") != null or std.mem.find(u8, r.ename, "no such") != null) return error.Missing;
            if (std.mem.find(u8, r.ename, "exists") != null) return error.Exists;
            if (std.mem.find(u8, r.ename, "not empty") != null) return error.NotEmpty;
            return error.Remote;
        }
        return r;
    }
    fn clunk(b: *Bridge, fid: u32) void {
        _ = b.call(.{ .kind = .Tclunk, .fid = fid }) catch {};
    }
    fn walk(b: *Bridge, from: u32, part: ?Str) !u32 {
        if (!b.nodes.contains(from)) return error.Missing;
        if (b.seq == p.nofid - 1) return error.NoFids;
        b.seq += 1;
        var m = p.Message{ .kind = .Twalk, .fid = from, .newfid = b.seq };
        if (part) |s| {
            m.names[0] = s;
            m.nwalk = 1;
        }
        const r = try b.call(m);
        if (r.nwalk != m.nwalk) return error.Missing;
        return b.seq;
    }
    fn stat(b: *Bridge, id: u32) !p.Stat {
        return p.Stat.decode((try b.call(.{ .kind = .Tstat, .fid = id })).stat);
    }
    fn wstat(b: *Bridge, fid: u32, changes: p.Stat) !void {
        var buf: [512]u8 = undefined;
        _ = try b.call(.{ .kind = .Twstat, .fid = fid, .stat = try changes.encode(&buf) });
    }
    fn attrs(b: *Bridge, out: *Io.Writer, id: u32, fid: u32) !void {
        try put(out, u64, b.seconds);
        try put(out, u32, b.nanos);
        try put(out, u32, 0);
        try b.attr(out, id, try b.stat(fid));
    }
    fn setattr(b: *Bridge, out: *Io.Writer, id: u32, data: Str) !void {
        // Linux fuse_setattr_in, protocol 7.23. A file handle remains
        // usable even if FORGET has already retired the lookup fid.
        if (data.len < 88) return error.Invalid;
        const F = struct {
            const mode = 1;
            const owner = 2 | 4;
            const size = 8;
            const atime = 16;
            const mtime = 32;
            const fh = 64;
            const atime_now = 128;
            const mtime_now = 256;
        };
        const valid = try get(u32, data, 0);
        const fid = if (valid & F.fh != 0)
            b.handle(data[8..]) catch return error.Stale
        else if (b.nodes.contains(id)) id else return error.Stale;
        if (valid & F.owner != 0) return error.NotPermitted; // no uid/gid mapping
        const size = try get(u64, data, 16);
        if (valid == F.size and size == 0) {
            // Synthetic servers can support OTRUNC without Twstat.
            const copy = try b.walk(id, null);
            defer b.clunk(copy);
            _ = try b.call(.{ .kind = .Topen, .fid = copy, .mode = 0x11 });
        } else {
            var changes = unchanged;
            if (valid & F.mode != 0) {
                const mode = try get(u32, data, 68);
                changes.mode = mode & 0o777;
                if (mode & 0o170000 == 0o040000) changes.mode |= 0x80000000;
            }
            if (valid & F.size != 0) changes.length = size;
            if (valid & (F.atime | F.mtime | F.atime_now | F.mtime_now) != 0) {
                const now: u32 = @truncate(@as(u64, @bitCast(Io.Timestamp.now(b.io, .real).toSeconds())));
                if (valid & (F.atime | F.atime_now) != 0) changes.atime = if (valid & F.atime_now != 0) now else @truncate(try get(u64, data, 32));
                if (valid & (F.mtime | F.mtime_now) != 0) changes.mtime = if (valid & F.mtime_now != 0) now else @truncate(try get(u64, data, 40));
            }
            try b.wstat(fid, changes);
        }
        try b.attrs(out, id, fid);
    }
    fn rename(b: *Bridge, id: u32, data: Str) !void {
        if (try get(u64, data, 0) != id) return error.CrossDevice;
        if (!b.nodes.contains(id)) return error.Stale;
        if (std.mem.findScalar(u8, data[8..], '/') != null) return error.Missing;
        const before = try name(data[8..]);
        const after = try name(data[9 + before.len ..]);
        for ([_]Str{ before, after }) |part| {
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.Invalid;
        }
        const fid = try b.walk(id, before);
        defer b.clunk(fid);
        var change = unchanged;
        change.name = after;
        try b.wstat(fid, change);
    }
    fn attr(b: *Bridge, out: *Io.Writer, id: u32, st: p.Stat) !void {
        const dir = st.mode & 0x80000000 != 0;
        for ([_]u64{ id, st.length, st.length / 512 + @as(u64, @intFromBool(st.length % 512 != 0)), st.atime, st.mtime, st.mtime }) |field| try put(out, u64, field);
        const mode: u32 = if (dir) 0o40000 else 0o100000;
        for ([_]u32{ 0, 0, 0, mode | (st.mode & 0o777), if (dir) 2 else 1, b.uid, b.gid, 0, 4096, 0 }) |field| try put(out, u32, field);
    }
    fn lookup(b: *Bridge, parent: u32, part: Str, out: *Io.Writer) !void {
        const fid = try b.walk(parent, part);
        errdefer b.clunk(fid);
        const info = try b.stat(fid);
        var id = fid;
        var it = b.nodes.iterator();
        while (it.next()) |entry| if (entry.value_ptr.qid == info.qid.path) {
            id = entry.key_ptr.*;
            entry.value_ptr.refs +|= 1;
            break;
        };
        if (id == fid) try b.nodes.put(b.a, id, .{ .qid = info.qid.path, .directory = info.qid.kind & 0x80 != 0 });
        for ([_]u64{ id, 1, 1, b.seconds }) |v| try put(out, u64, v);
        try put(out, u32, 0);
        try put(out, u32, b.nanos);
        try b.attr(out, id, info);
        if (id != fid) b.clunk(fid);
    }
    fn forget(b: *Bridge, id: u32, refs: u64) void {
        if (id == 1) return;
        const node = b.nodes.getPtr(id) orelse return;
        node.refs -|= refs;
        if (node.refs == 0) {
            _ = b.nodes.remove(id);
            b.clunk(id);
        }
    }
    fn remember(b: *Bridge, fid: u32, r: p.Message, out: *Io.Writer) !void {
        const unit = if (r.iounit == 0) b.c.limit - 24 else @min(r.iounit, b.c.limit - 24);
        try b.handles.put(b.a, fid, .{ .unit = unit });
        try put(out, u64, fid);
        try put(out, u64, 0);
    }
    fn handle(b: *Bridge, data: Str) !u32 {
        const id = std.math.cast(u32, try get(u64, data, 0)) orelse return error.Invalid;
        if (!b.handles.contains(id)) return error.Invalid;
        return id;
    }
    fn directory(b: *Bridge, fid: u32, off: u64, count: usize, out: *Io.Writer) !void {
        const h = b.handles.getPtr(fid).?;
        if (h.dir == null) {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(b.a);
            while (true) {
                const reply = try b.call(.{ .kind = .Tread, .fid = fid, .offset = buf.items.len, .count = h.unit });
                if (reply.data.len == 0) break;
                if (buf.items.len > 64 * 1024 * 1024) return error.LargeDirectory;
                try buf.appendSlice(b.a, reply.data);
            }
            h.dir = buf;
        }
        const data = h.dir.?.items;
        var i = std.math.cast(usize, off) orelse return error.Invalid;
        var left = count;
        while (i < data.len) {
            if (data.len - i < 2) return error.Invalid;
            const n = 2 + @as(usize, std.mem.readInt(u16, data[i..][0..2], .little));
            if (n > data.len - i) return error.Invalid;
            const st = try p.Stat.decode(data[i..][0..n]);
            const len = std.mem.alignForward(usize, 24 + st.name.len, 8);
            if (len > left) break;
            i += n;
            try put(out, u64, 0);
            try put(out, u64, i);
            try put(out, u32, @intCast(st.name.len));
            try put(out, u32, if (st.mode & 0x80000000 != 0) 4 else 8);
            try out.writeAll(st.name);
            try out.splatByteAll(0, len - 24 - st.name.len);
            left -= len;
        }
    }
    fn request(b: *Bridge, op: u32, id: u32, data: Str, out: *Io.Writer) !void {
        switch (op) {
            26 => { // INIT
                if (try get(u32, data, 0) != 7 or try get(u32, data, 4) < 23) return error.BadVersion;
                for ([_]u32{ 7, 23, 0, 0, 0, 65536, 1000000000 }) |v| try put(out, u32, v);
                try out.splatByteAll(0, 36);
            },
            1 => try b.lookup(id, try name(data), out),
            2 => b.forget(id, try get(u64, data, 0)),
            42 => {
                const n = try get(u32, data, 0);
                if (data.len < 8 or n > (data.len - 8) / 16) return error.Invalid;
                for (0..n) |i| b.forget(std.math.cast(u32, try get(u64, data, 8 + 16 * i)) orelse continue, try get(u64, data, 16 + 16 * i));
            },
            3 => {
                if (!b.nodes.contains(id)) return error.Missing;
                try b.attrs(out, id, id);
            },
            4 => try b.setattr(out, id, data),
            12 => try b.rename(id, data),
            34 => { // ACCESS checks the server's permissions on a disposable fid.
                const mask = try get(u32, data, 0);
                const modes = [_]u8{ 0, 3, 1, 2, 0, 3, 2, 2 };
                if (mask >= modes.len) return error.Invalid;
                const node = b.nodes.get(id) orelse return error.Stale;
                const fid = try b.walk(id, null);
                defer b.clunk(fid);
                _ = try b.call(.{ .kind = .Topen, .fid = fid, .mode = if (node.directory) 0 else modes[mask] });
            },
            14, 27 => {
                const flags = try get(u32, data, 0);
                const mode: u8 = @intCast((flags & 3) | if (flags & 0x200 != 0) @as(u32, 16) else 0);
                const node = b.nodes.get(id) orelse return error.Stale;
                if (op == 27 and !node.directory) return error.NotDirectory;
                if (mode != 0 and node.directory) return error.IsDirectory;
                const fid = try b.walk(id, null);
                errdefer b.clunk(fid);
                try b.remember(fid, try b.call(.{ .kind = .Topen, .fid = fid, .mode = mode }), out);
            },
            15, 16, 28 => {
                const fid = try b.handle(data);
                const off = try get(u64, data, 8);
                const size = try get(u32, data, 16);
                if (size > max or off > std.math.maxInt(u64) - @as(u64, size)) return error.Invalid;
                if (op == 28) return b.directory(fid, off, size, out);
                if (op == 16 and (data.len < 40 or data.len - 40 < size)) return error.Invalid;
                var done: u32 = 0;
                while (done < size) {
                    const n = @min(b.handles.get(fid).?.unit, size - done);
                    if (op == 15) {
                        const r = try b.call(.{ .kind = .Tread, .fid = fid, .offset = off + done, .count = n });
                        if (r.data.len > n) return error.Invalid;
                        try out.writeAll(r.data);
                        if (r.data.len < n) break;
                        done += n;
                    } else {
                        const r = try b.call(.{ .kind = .Twrite, .fid = fid, .offset = off + done, .data = data[40 + done ..][0..n] });
                        if (r.count > n) return error.Invalid;
                        done += r.count;
                        if (r.count < n) break;
                    }
                }
                if (op == 16) try put(out, u64, done);
            },
            18, 29 => {
                const fid = try b.handle(data);
                var item = b.handles.fetchRemove(fid).?;
                if (item.value.dir) |*dir| dir.deinit(b.a);
                b.clunk(fid);
            },
            9, 35 => {
                const skip: usize = if (op == 9) 8 else 16;
                if (data.len < skip) return error.Invalid;
                const part = try name(data[skip..]);
                const perm = (try get(u32, data, if (op == 9) 0 else 4) & 0o777) | if (op == 9) @as(u32, 0x80000000) else 0;
                const fid = try b.walk(id, null);
                errdefer b.clunk(fid);
                const r = try b.call(.{ .kind = .Tcreate, .fid = fid, .name = part, .perm = perm, .mode = if (op == 9) 0 else @intCast((try get(u32, data, 0)) & 3) });
                try b.lookup(id, part, out);
                if (op == 9) b.clunk(fid) else try b.remember(fid, r, out);
            },
            10, 11 => {
                const fid = try b.walk(id, try name(data));
                _ = try b.call(.{ .kind = .Tremove, .fid = fid });
            },
            17 => try out.splatByteAll(0, 80), // STATFS has no 9P equivalent.
            20, 30 => {
                if (data.len < 16) return error.Invalid;
                const fid = b.handle(data) catch return error.Stale;
                try b.wstat(fid, unchanged);
            },
            25, 38 => {},
            else => return error.Unsupported,
        }
    }
    fn dispatch(b: *Bridge, frame: Str, buf: []u8) !Str {
        if (frame.len < 40 or try get(u32, frame, 0) != frame.len) return error.Invalid;
        const op = try get(u32, frame, 4);
        const id = std.math.cast(u32, try get(u64, frame, 16)) orelse return error.Invalid;
        var out = Io.Writer.fixed(buf[16..]);
        var result: i32 = 0;
        b.request(op, id, frame[40..], &out) catch |err| {
            out.end = 0;
            result = switch (err) {
                error.NotPermitted => -1,
                error.Missing => -2,
                error.CrossDevice => -18,
                error.NotDirectory => -20,
                error.IsDirectory => -21,
                error.Stale => -116,
                error.Denied => -13,
                error.Exists => -17,
                error.NotEmpty => -39,
                error.Unsupported => -38,
                error.Invalid => -22,
                else => -5,
            };
        };
        if (op == 2 or op == 42) return "";
        const n = 16 + out.end;
        std.mem.writeInt(u32, buf[0..4], @intCast(n), endian);
        std.mem.writeInt(i32, buf[4..8], result, endian);
        @memcpy(buf[8..16], frame[8..16]);
        return buf[0..n];
    }
};

fn kernel(io: Io, b: *Bridge, point: [:0]const u8, input: []u8, output: []u8) !void {
    if (Host != .linux) return error.UnsupportedMount;
    const dev = try Io.Dir.cwd().openFile(io, "/dev/fuse", .{ .mode = .read_write });
    defer dev.close(io);
    b.uid = linux.getuid();
    b.gid = linux.getgid();
    var opts: [192]u8 = undefined;
    const options = try std.fmt.bufPrintSentinel(&opts, "fd={d},rootmode=40000,user_id={d},group_id={d},max_read={d}", .{ dev.handle, b.uid, b.gid, max }, 0);
    if (linux.errno(linux.mount("9pfuse", point.ptr, "fuse", 2 | 4, @intFromPtr(options.ptr))) != .SUCCESS) return error.MountFailed;
    while (true) {
        const n = try dev.readStreaming(io, &.{input});
        const reply = try b.dispatch(input[0..n], output);
        if (reply.len != 0) try dev.writeStreamingAll(io, reply);
        if (try get(u32, input, 4) == 38) break;
    }
}
fn usage() u8 {
    std.debug.print("usage: 9pfuse [-D] [-A attrtimeout] [-a aname] address mtpt\n", .{});
    return 1;
}
pub fn run(io: Io, a: Alloc, user: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var debug = false;
    var timeout: f64 = 1;
    var spec: Str = "";
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        if (std.mem.eql(u8, flag, "-D")) {
            debug = true;
            continue;
        }
        if (flag[1] != 'a' and flag[1] != 'A') return usage();
        const value: Str = if (flag.len > 2) flag[2..] else blk: {
            if (args.len == 0) return usage();
            defer args = args[1..];
            break :blk args[0];
        };
        if (flag[1] == 'a') spec = value else timeout = std.fmt.parseFloat(f64, value) catch return usage();
    }
    if (args.len != 2 or !(timeout >= 0 and timeout < 4294967296)) return usage();
    const stdio = std.mem.eql(u8, args[1], "-");
    if (!stdio and Host != .linux) return error.UnsupportedMount;
    const path = if (std.fs.path.isAbsolute(args[0])) try std.mem.concat(a, u8, &.{ "unix!", args[0] }) else null;
    defer if (path) |s| a.free(s);
    var s: client.Session = undefined;
    try s.connect(io, path orelse args[0], user, spec, debug);
    defer s.close(io);
    var b = Bridge{ .io = io, .a = a, .c = &s.client, .seconds = @intFromFloat(timeout), .nanos = @intFromFloat((timeout - @floor(timeout)) * 1e9) };
    defer b.deinit();
    const root = try b.stat(1);
    try b.nodes.put(a, 1, .{ .qid = root.qid.path, .directory = root.qid.kind & 0x80 != 0 });
    const input = try a.alloc(u8, max + 4096);
    defer a.free(input);
    const output = try a.alloc(u8, max + 4096);
    defer a.free(output);
    if (!stdio) {
        try kernel(io, &b, args[1], input, output);
        return 0;
    }
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    while (try @import("lib9p.zig").receiveFrame(&r.interface, input)) |packet| {
        try out.writeAll(try b.dispatch(packet, output));
        try out.flush();
        if (try get(u32, packet, 4) == 38) break;
    }
    return 0;
}

test "FUSE sync and timestamp updates send partial Twstat and propagate server errors" {
    for ([_]u32{ 20, 30, 4 }) |op| {
        var reply: [64]u8 = undefined;
        var reader = Io.Reader.fixed(try (p.Message{ .kind = .Rerror, .tag = 0, .ename = "permission denied" }).encode(&reply));
        var sent: [256]u8 = undefined;
        var wire = Io.Writer.fixed(&sent);
        var c = client.Client{ .reader = &reader, .writer = &wire };
        var b = Bridge{ .a = std.testing.allocator, .io = std.testing.io, .c = &c };
        defer b.deinit();
        try b.handles.put(b.a, 7, .{ .unit = 4096 });
        var data: [88]u8 = @splat(0);
        var expected = unchanged;
        if (op == 4) {
            std.mem.writeInt(u32, data[0..4], 16 | 32 | 64, endian);
            std.mem.writeInt(u64, data[8..16], 7, endian);
            std.mem.writeInt(u64, data[32..40], 17, endian);
            std.mem.writeInt(u64, data[40..48], 19, endian);
            expected.atime = 17;
            expected.mtime = 19;
        } else std.mem.writeInt(u64, data[0..8], 7, endian);
        var out = Io.Writer.fixed(&.{});
        try std.testing.expectError(error.Denied, b.request(op, 3, &data, &out));
        const msg = try p.Message.decode(wire.buffered());
        try std.testing.expect(msg.kind == .Twstat and msg.fid == 7);
        try std.testing.expectEqualDeep(expected, try p.Stat.decode(msg.stat));
    }
}
