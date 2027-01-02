const std = @import("std");
const p = @import("ninep.zig");
const fmt = @import("format.zig");
const Io = std.Io;
const Str = []const u8;
const Msg = p.Message;
const Args = []const [:0]const u8;
const Operation = enum { read, write, create, rm, stat, ls, rdwr, con, readfd, writefd };
const capacity = 8192 + 24;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn dial(io: Io, address: Str) !Io.net.Stream {
    return dialService(io, address, "9fs");
}
pub fn dialService(io: Io, address: Str, default: Str) !Io.net.Stream {
    if (std.mem.startsWith(u8, address, "unix!")) {
        const endpoint = try Io.net.UnixAddress.init(address[5..]);
        return endpoint.connect(io);
    }
    var fields = std.mem.splitScalar(u8, address, '!');
    const first = fields.next().?;
    const host = if (eq(first, "tcp")) fields.next() orelse return error.InvalidAddress else first;
    const service = fields.next() orelse default;
    if (fields.next() != null) return error.InvalidAddress;
    const port: u16 = if (eq(service, "9fs")) 564 else if (eq(service, "exportfs")) 17007 else if (eq(service, "venti")) 17034 else try std.fmt.parseInt(u16, service, 10);
    const addr = Io.net.IpAddress.parse(host, port) catch {
        const dns = try Io.net.HostName.init(host);
        return dns.connect(io, port, .{ .mode = .stream });
    };
    return addr.connect(io, .{ .mode = .stream });
}

/// Share an already negotiated 9P connection between concurrent callers.
/// Keep the multiplexer and session at stable addresses until deinit. During
/// that time, use a separate client() per caller instead of the base client.
/// The allocator must support concurrent calls from these clients.
pub const Multiplexer = struct {
    const Packet = struct { tag: u16, bytes: []u8 };
    const Dispatcher = @import("mux.zig").Mux(Msg, Packet, Transport);
    const Transport = struct {
        base: *Client,
        allocator: std.mem.Allocator,

        pub fn send(t: *Transport, tag: u32, request: Msg) !void {
            var msg = request;
            msg.tag = @intCast(tag);
            try @import("lib9p.zig").send(t.base.writer, try msg.encode(t.base.frame[0..t.base.limit]));
        }
        pub fn receive(t: *Transport, block: bool) !?Packet {
            if (!block) return null;
            var buf: [capacity]u8 = undefined;
            const frame = try @import("lib9p.zig").receiveFrame(t.base.reader, buf[0..t.base.limit]) orelse return null;
            return .{
                .tag = std.mem.readInt(u16, frame[5..7], .little),
                .bytes = try t.allocator.dupe(u8, frame),
            };
        }
        pub fn discard(t: *Transport, reply: Packet) void {
            t.allocator.free(reply.bytes);
        }
    };

    transport: Transport,
    dispatcher: Dispatcher,
    fid_lock: Io.Mutex,
    free_fids: std.ArrayList(u32),
    next_fid: u32,
    root_file: ?File,

    pub fn init(m: *Multiplexer, io: Io, allocator: std.mem.Allocator, base: *Client) !void {
        if (base.shared != null) return error.Busy;
        m.fid_lock = .init;
        m.free_fids = .empty;
        m.next_fid = 0;
        m.transport = .{ .base = base, .allocator = allocator };
        m.dispatcher = try Dispatcher.init(io, allocator, &m.transport, 0, 256);
        errdefer m.dispatcher.deinit(allocator);
        m.root_file = null;
        if (base.root_fid != p.nofid) {
            // Give the borrowed root a separate reply buffer like other
            // multiplexed files. The session still owns its fid.
            const c = try allocator.create(Client);
            c.* = m.client(base.root_fid);
            c.root_fid = base.root_fid;
            c.root_qid = base.root_qid;
            m.root_file = .{ .client = c, .fid = base.root_fid, .qid = base.root_qid };
        }
    }

    /// fsroot borrows the current file until setRoot or deinit. Do not
    /// close it or share its reply buffer between concurrent calls.
    pub fn root(m: *const Multiplexer) ?*const File {
        return if (m.root_file) |*f| f else null;
    }

    /// fssetroot takes ownership of a managed fid. As in lib9pclient,
    /// replacement returns the old number without clunking it. Only
    /// change the root while no other callers are using the multiplexer.
    pub fn setRoot(m: *Multiplexer, file: ?File) !void {
        if (file) |f| {
            if (!f.managed or f.client.shared != m) return error.WrongSession;
            if (m.root_file) |old| if (old.client == f.client) return;
        }
        m.dropRoot(false);
        m.root_file = file;
    }

    fn dropRoot(m: *Multiplexer, clunk: bool) void {
        const f = m.root_file orelse return;
        m.root_file = null;
        if (!f.managed) {
            m.transport.allocator.destroy(f.client);
        } else if (clunk) {
            f.close();
        } else {
            f.release();
        }
    }

    /// Join callers and close non-root managed files first. The original
    /// session retains its connection and any root it supplied to init.
    pub fn deinit(m: *Multiplexer) void {
        m.dropRoot(true);
        m.free_fids.deinit(m.transport.allocator);
        m.dispatcher.deinit(m.transport.allocator);
        m.* = undefined;
    }
    /// Each caller supplies its own fid. The root fid is shared.
    pub fn client(m: *Multiplexer, fid: u32) Client {
        const base = m.transport.base;
        return .{
            .reader = base.reader,
            .writer = base.writer,
            .limit = base.limit,
            .unit = base.unit,
            .root_fid = if (m.root_file) |f| f.fid else p.nofid,
            .root_qid = if (m.root_file) |f| f.qid else .{},
            .fid = fid,
            .debug = base.debug,
            .quiet = base.quiet,
            .shared = m,
        };
    }

    // _fsgetfid hands out ascending numbers in chunks of 32. Reserve enough
    // space for every live fid so returning a number never needs to allocate.
    fn getFid(m: *Multiplexer) !u32 {
        const io = m.dispatcher.io;
        try m.fid_lock.lock(io);
        defer m.fid_lock.unlock(io);
        if (m.free_fids.pop()) |id| return id;
        if (m.next_fid == p.nofid) return error.NoFids;
        const end = m.next_fid +| 32;
        try m.free_fids.ensureTotalCapacity(m.transport.allocator, end);
        var id = end;
        while (id > m.next_fid) {
            id -= 1;
            if (id != m.transport.base.root_fid) m.free_fids.appendAssumeCapacity(id);
        }
        m.next_fid = end;
        return m.free_fids.pop().?;
    }
    fn putFid(m: *Multiplexer, id: u32) void {
        const io = m.dispatcher.io;
        m.fid_lock.lockUncancelable(io);
        defer m.fid_lock.unlock(io);
        m.free_fids.appendAssumeCapacity(id);
    }
    // Reserve an unpublished fid. Failed requests return it to the pool
    // without issuing a Tclunk for a fid the server never established.
    fn reserve(m: *Multiplexer) !File {
        const a = m.transport.allocator;
        const c = try a.create(Client);
        errdefer a.destroy(c);
        c.* = m.client(try m.getFid());
        return .{ .client = c, .fid = c.fid, .managed = true };
    }

    /// fsauth returns a managed file for the caller's authentication
    /// exchange. Close it separately after attach, including on failure.
    pub fn auth(m: *Multiplexer, user: Str, aname: Str) !File {
        var f = try m.reserve();
        errdefer f.release();
        f.qid = (try f.client.call(.{ .kind = .Tauth, .afid = f.fid, .uname = user, .aname = aname })).qid;
        return f;
    }

    /// fsattach borrows the optional authentication fid. The returned
    /// root can be walked independently of the original session's root.
    pub fn attach(m: *Multiplexer, auth_file: ?*const File, user: Str, aname: ?Str) !File {
        if (auth_file) |a| if (a.client.shared != m) return error.WrongSession;
        var f = try m.reserve();
        errdefer f.release();
        f.qid = (try f.client.call(.{
            .kind = .Tattach,
            .fid = f.fid,
            .afid = if (auth_file) |a| a.fid else p.nofid,
            .uname = user,
            .aname = aname orelse "",
        })).qid;
        return f;
    }

    /// Each managed file owns its fid until close or remove. Do not
    /// interleave manually numbered clients with managed operations.
    pub fn walk(m: *Multiplexer, path: Str) !File {
        const f = m.root() orelse return error.NoRoot;
        return f.walk(path);
    }

    fn walkFrom(m: *Multiplexer, fid: u32, qid: p.Qid, path: Str) !File {
        if (fid == p.nofid) return error.NoRoot;
        var f = try m.reserve();
        errdefer f.release();
        f.client.root_fid = fid;
        f.client.root_qid = qid;
        f.qid = try f.client.walkQid(path);
        return f;
    }

    pub fn open(m: *Multiplexer, path: Str, mode: u8) !File {
        var f = try m.walk(path);
        errdefer f.close();
        try f.open(mode);
        return f;
    }
    pub fn create(m: *Multiplexer, path: Str, mode: u8, perm: u32) !File {
        const parts = std.mem.cutScalarLast(u8, path, '/') orelse .{ "", path };
        var f = try m.walk(parts[0]);
        errdefer f.close();
        try f.create(parts[1], mode, perm);
        return f;
    }
    pub fn remove(m: *Multiplexer, path: Str) !void {
        try (try m.walk(path)).remove();
    }

    fn exchange(m: *Multiplexer, c: *Client, request: Msg) !Msg {
        // Tversion uses NOTAG and requires exclusive access to the session.
        if (request.kind == .Tversion) return error.Busy;
        if (c.debug) {
            var trace_msg = request;
            trace_msg.tag = 0;
            Client.trace("<-", &trace_msg);
        }
        const reply = try m.dispatcher.rpc(request);
        defer m.transport.discard(reply);
        @memcpy(c.frame[0..reply.bytes.len], reply.bytes);
        return Msg.decode(c.frame[0..reply.bytes.len]);
    }
};

// Single outstanding request per client. The result borrows frame until the next call.
pub const Client = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    frame: [capacity]u8 = undefined,
    limit: u32 = capacity,
    unit: u32 = 4096,
    tag: u16 = 0,
    root_fid: u32 = 1,
    root_qid: p.Qid = .{},
    walked: ?struct { fid: u32, qid: p.Qid } = null,
    fid: u32 = 2,
    debug: bool = false,
    quiet: bool = false,
    shared: ?*Multiplexer = null,
    remote_error: Str = "", // Rerror text, valid until the next request.

    fn nextTag(c: *Client, pending: ?u16) u16 {
        while (true) {
            const tag = c.tag;
            c.tag = if (tag == p.notag - 1) 0 else tag + 1;
            if (tag != pending) return tag;
        }
    }
    fn trace(prefix: Str, msg: *const Msg) void {
        var buf: [512]u8 = undefined;
        std.debug.print("{s} {s}\n", .{ prefix, p.fcallfmt(&buf, msg) });
    }

    fn send(c: *Client, request: Msg, pending: ?u16) !u16 {
        var t = request;
        // lib9pclient prints the request before mux assigns its wire tag.
        if (c.debug) {
            t.tag = 0;
            trace("<-", &t);
        }
        t.tag = if (t.kind == .Tversion) p.notag else c.nextTag(pending);
        try c.writer.writeAll(try t.encode(c.frame[0..c.limit]));
        try c.writer.flush();
        return t.tag;
    }
    /// Forward a request preserving an Rerror for a downstream 9P client.
    pub fn exchange(c: *Client, request: Msg) !Msg {
        const tag = if (c.shared == null) try c.send(request, null) else null;
        const r = if (c.shared) |m| try m.exchange(c, request) else try receive(c.reader, c.frame[0..c.limit]);
        if (c.debug) trace("->", &r);
        if (tag != null and r.tag != tag.?) return error.InvalidTag;
        if (r.kind != .Rerror and @as(u16, @backingInt(r.kind)) != @as(u16, @backingInt(request.kind)) + 1) return error.UnexpectedReply;
        return r;
    }
    pub fn call(c: *Client, request: Msg) !Msg {
        // lib9pclient reuses the first available tag for synchronous calls.
        // Forwarded requests use exchange directly and keep their sequence.
        c.tag = 0;
        const r = try c.exchange(request);
        if (r.kind == .Rerror) {
            c.remote_error = r.ename;
            if (!c.quiet) std.debug.print("9p: {s}\n", .{r.ename});
            return error.Remote;
        }
        return r;
    }
    /// fsversion sends the C string in buf and replaces it with the
    /// server's bounded reply. Use only on an exclusive connection.
    pub fn version(c: *Client, msize: u32, buf: []u8) !u32 {
        if (c.shared != null) return error.Busy;
        // A new Tversion may exceed the previously negotiated msize.
        const previous = c.limit;
        c.limit = capacity;
        errdefer c.limit = previous;
        const r = try c.call(.{ .kind = .Tversion, .msize = msize, .version = std.mem.sliceTo(buf, 0) });
        if (r.msize <= 24 or r.msize > capacity) return error.BadVersion;
        _ = @import("utf.zig").strecpy(buf, r.version);
        c.limit = r.msize;
        c.unit = @min(4096, c.limit - 24);
        return c.limit;
    }

    /// Negotiate before initializing a Multiplexer for authentication.
    /// Set root_fid to nofid on a client without a preallocated root.
    pub fn negotiate(c: *Client) !void {
        var buf: [20]u8 = undefined;
        _ = @import("utf.zig").strecpy(&buf, "9P2000");
        _ = try c.version(8192, &buf);
    }
    pub fn mount(c: *Client, user: Str, aname: Str) !void {
        try c.negotiate();
        try c.attachRoot(user, aname);
    }
    fn attachRoot(c: *Client, user: Str, aname: Str) !void {
        c.root_qid = (try c.call(.{ .kind = .Tattach, .fid = c.root_fid, .uname = user, .aname = aname })).qid;
    }
    /// nsopen releases its mount even on failure. The returned file
    /// borrows this client and remains usable until closed.
    pub fn openAndUnmount(c: *Client, path: Str, mode: u8) !File {
        if (c.root_fid == p.nofid) return error.NoRoot;
        defer c.unmount();
        try c.walk(path);
        var f = c.file();
        errdefer f.close();
        try f.open(mode);
        return f;
    }

    /// Drop the attached root while preserving the underlying stream.
    pub fn unmount(c: *Client) void {
        if (c.root_fid == p.nofid) return;
        (File{ .client = c, .fid = c.root_fid }).close();
        c.root_fid = p.nofid;
        c.root_qid = .{};
    }

    pub fn walk(c: *Client, path: Str) !void {
        _ = try c.walkQid(path);
    }
    fn walkQid(c: *Client, path: Str) !p.Qid {
        if (c.root_fid == p.nofid) return error.NoRoot;
        var rest = std.mem.sliceTo(path, 0);
        var t = Msg{ .kind = .Twalk, .fid = c.root_fid, .newfid = c.fid };
        errdefer if (t.fid != c.root_fid) c.file().close();
        while (true) {
            // fswalk collects a batch before skipping any following dots
            // or empty elements. They may form a final zero-name walk.
            t.nwalk = 0;
            while (rest.len != 0 and t.nwalk < p.max_walk) {
                const parts = std.mem.cutScalar(u8, rest, '/') orelse .{ rest, "" };
                rest = parts[1];
                if (parts[0].len == 0 or eq(parts[0], ".")) continue;
                t.names[t.nwalk] = parts[0];
                t.nwalk += 1;
            }
            const reply = try c.call(t);
            if (reply.nwalk != t.nwalk) return error.PartialWalk;
            if (rest.len == 0) {
                const qid = if (reply.nwalk == 0) c.root_qid else reply.qids[reply.nwalk - 1];
                c.walked = .{ .fid = c.fid, .qid = qid };
                return qid;
            }
            t.fid = c.fid;
        }
    }
    /// Path operations walk from root_fid and require c.fid to be unused.
    /// The returned strings borrow storage and survive further RPCs.
    pub fn statPath(c: *Client, path: Str, storage: []u8) !p.Stat {
        try c.walk(path);
        defer c.file().close();
        return c.file().statInto(storage);
    }
    pub fn wstatPath(c: *Client, path: Str, changes: p.Stat) !void {
        try c.walk(path);
        defer c.file().close();
        try c.file().wstat(changes);
    }
    pub fn access(c: *Client, path: Str, mode: u32) !void {
        if (mode == 0) {
            var storage: [capacity]u8 = undefined;
            _ = try c.statPath(path, &storage);
            return;
        }
        // fsaccess approximates combinations involving execute permission.
        const modes = [_]u8{ 0, 3, 1, 2, 0, 3, 2, 2 };
        try c.walk(path);
        defer c.file().close();
        _ = try c.call(.{ .kind = .Topen, .fid = c.fid, .mode = modes[mode & 7] });
    }
    pub fn open(c: *Client, mode: u8) !void {
        const r = try c.call(.{ .kind = .Topen, .fid = c.fid, .mode = mode });
        if (r.iounit != 0) c.unit = @min(c.unit, r.iounit);
    }
    pub fn read(c: *Client, offset: u64) !Str {
        const r = try c.call(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit });
        if (r.data.len > c.unit) return error.InvalidLength;
        return r.data;
    }
    pub fn write(c: *Client, offset: u64, bytes: Str) !void {
        var at = offset;
        try c.writeAt(&at, bytes);
    }
    pub fn writeAt(c: *Client, offset: *u64, bytes: Str) !void {
        var rest = bytes;
        while (true) {
            const data = rest[0..@min(rest.len, c.unit)];
            const n = try c.writeChunk(c.fid, offset.*, data);
            offset.* +%= n;
            rest = rest[n..];
            if (rest.len == 0) break;
        }
    }
    fn writeChunk(c: *Client, fid: u32, offset: u64, data: Str) !usize {
        const r = try c.call(.{ .kind = .Twrite, .fid = fid, .offset = offset, .data = data });
        if (r.count > data.len) return error.InvalidLength;
        if (r.count == 0 and data.len != 0) return error.ShortWrite;
        return r.count;
    }
    /// fsqid reports the result of the walk even after open or create.
    pub fn file(c: *Client) File {
        const qid = if (c.walked) |w| if (w.fid == c.fid) w.qid else p.Qid{} else p.Qid{};
        return .{ .client = c, .fid = c.fid, .qid = qid };
    }
    pub fn stat(c: *Client) !p.Stat {
        return c.file().stat();
    }
};

/// A cursor for one fid. A File returned by Multiplexer owns its client
/// and must be closed or removed exactly once. Client.file borrows its
/// client. Positioned operations leave the cursor unchanged.
pub const File = struct {
    client: *Client,
    fid: u32,
    offset: i64 = 0,

    managed: bool = false,
    qid: p.Qid = .{},
    mode: ?u8 = null,

    fn release(f: File) void {
        if (f.client.walked) |w| {
            if (w.fid == f.fid) f.client.walked = null;
        }
        if (!f.managed) return;
        const m = f.client.shared.?;
        m.putFid(f.fid);
        m.transport.allocator.destroy(f.client);
    }
    /// fswalk clones an unopened fid, including for an empty path.
    pub fn walk(f: File, path: Str) !File {
        const shared = f.client.shared orelse return error.NotMultiplexed;
        return shared.walkFrom(f.fid, f.qid, path);
    }

    /// Like fsfopen and fsfcreate, retain the qid obtained by walking.
    pub fn open(f: *File, mode: u8) !void {
        _ = try f.client.call(.{ .kind = .Topen, .fid = f.fid, .mode = mode });
        f.mode = mode;
    }
    pub fn create(f: *File, name: Str, mode: u8, perm: u32) !void {
        _ = try f.client.call(.{ .kind = .Tcreate, .fid = f.fid, .name = name, .mode = mode, .perm = perm });
        f.mode = mode;
    }
    /// Tremove implicitly clunks the fid even when the server refuses.
    pub fn remove(f: File) !void {
        defer f.release();
        _ = try f.client.call(.{ .kind = .Tremove, .fid = f.fid });
    }

    /// fsclose ignores clunk errors. Use a separate frame to preserve the
    /// caller's Rerror text when cleaning up a failed path operation.
    pub fn close(f: File) void {
        defer f.release();
        const c = f.client;
        var cleanup = Client{ .reader = c.reader, .writer = c.writer, .limit = c.limit, .debug = c.debug, .quiet = true, .shared = c.shared };
        _ = cleanup.call(.{ .kind = .Tclunk, .fid = f.fid }) catch {};
    }
    pub fn statInto(f: File, storage: []u8) !p.Stat {
        const r = try f.client.call(.{ .kind = .Tstat, .fid = f.fid });
        const result = try p.Stat.convM2D(r.stat, storage);
        if (result.consumed != r.stat.len) return error.InvalidLength;
        return result.entry;
    }
    pub fn wstat(f: File, changes: p.Stat) !void {
        var buf: [capacity]u8 = undefined;
        const size = changes.sizeD2M();
        if (size + 13 > f.client.limit) return error.InvalidLength;
        if (try changes.convD2M(&buf) != size) return error.InvalidLength;
        _ = try f.client.call(.{ .kind = .Twstat, .fid = f.fid, .stat = buf[0..size] });
    }
    pub fn stat(f: File) !p.Stat {
        const r = try f.client.call(.{ .kind = .Tstat, .fid = f.fid });
        return p.Stat.decode(r.stat);
    }
    pub fn seek(f: *File, delta: i64, base: @import("bio.zig").Whence) !i64 {
        const origin: i128 = switch (base) {
            .start => 0,
            .current => f.offset,
            .end => (try f.stat()).length,
        };
        const pos = origin + delta;
        // fsseek only checks negative positions for relative seeks.
        if (pos > std.math.maxInt(i64) or (base != .start and pos < 0)) return error.InvalidOffset;
        f.offset = @intCast(pos);
        return f.offset;
    }
    pub fn pread(f: File, buf: []u8, offset: u64) !usize {
        const count: u32 = @intCast(@min(buf.len, f.client.limit - 24));
        const r = try f.client.call(.{ .kind = .Tread, .fid = f.fid, .offset = offset, .count = count });
        const n = @min(count, r.data.len);
        @memcpy(buf[0..n], r.data[0..n]);
        return n;
    }
    pub fn read(f: *File, buf: []u8) !usize {
        const n = try f.pread(buf, @bitCast(f.offset));
        f.offset +%= @intCast(n);
        return n;
    }
    pub fn readn(f: *File, buf: []u8) !usize {
        var total: usize = 0;
        while (total < buf.len) {
            const n = f.read(buf[total..]) catch |err| return if (total == 0) err else total;
            if (n == 0) break;
            total += n;
        }
        return total;
    }
    pub fn pwrite(f: File, data: Str, offset: u64) !usize {
        var total: usize = 0;
        while (true) {
            const chunk = data[total..][0..@min(data.len - total, f.client.limit - 24)];
            const n = f.client.writeChunk(f.fid, offset +% total, chunk) catch |err| return if (total == 0) err else total;
            total += n;
            if (total == data.len) return total;
        }
    }
    pub fn write(f: *File, data: Str) !usize {
        const n = try f.pwrite(data, @bitCast(f.offset));
        f.offset +%= @intCast(n);
        return n;
    }

    /// fsprint and fsvprint use a 256-byte Fmt buffer. Flush whole
    /// runes through fswrite and retain cursor progress on a short write.
    pub fn print(f: *File, format: Str, args: []const fmt.Arg) !usize {
        const FidFormat = struct {
            file: *File,
            out: Io.Writer,
            committed: usize = 0,

            fn flush(out: *Io.Writer) Io.Writer.Error!void {
                if (out.end == 0) return;
                const state: *@This() = @fieldParentPtr("out", out);
                const n = state.file.write(out.buffered()) catch return error.WriteFailed;
                if (n != out.end) return error.WriteFailed;
                state.committed += n;
                out.end = 0;
            }

            fn drain(out: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
                const n = fmt.fillRunes(out, data, splat);
                if (out.end == 0) return error.WriteFailed;
                try flush(out);
                return n;
            }
        };
        var buf: [256]u8 = undefined;
        var state = FidFormat{ .file = f, .out = .{
            .buffer = &buf,
            .vtable = &.{ .drain = FidFormat.drain, .flush = FidFormat.flush },
        } };
        try fmt.fmtprint(&state.out, format, args);
        try state.out.flush();
        return state.committed;
    }
    pub const vprint = print;

    /// fsdirread expects one read containing only complete stat records.
    pub fn dirRead(f: *File, a: std.mem.Allocator) !Directory {
        return f.readDirectory(a, false);
    }

    /// fsdirreadall packages all bytes together, even across reply boundaries.
    pub fn dirReadAll(f: *File, a: std.mem.Allocator) !Directory {
        return f.readDirectory(a, true);
    }

    fn readDirectory(f: *File, a: std.mem.Allocator, all: bool) !Directory {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(a);
        const quiet = f.client.quiet;
        defer f.client.quiet = quiet;
        while (true) {
            var buf: [capacity - 24]u8 = undefined;
            const n = f.read(&buf) catch |err| {
                if (data.items.len == 0) return err;
                break;
            };
            if (n == 0) break;
            try data.appendSlice(a, buf[0..n]);
            if (!all) break;
            // A subsequent read error ends the listing like EOF.
            f.client.quiet = true;
        }

        const bytes = try data.toOwnedSlice(a);
        errdefer a.free(bytes);
        var entries: std.ArrayList(p.Stat) = .empty;
        defer entries.deinit(a);
        var rest = bytes;
        while (rest.len != 0) {
            if (rest.len < 2) return error.MalformedDirectory;
            const size = 2 + @as(usize, std.mem.readInt(u16, rest[0..2], .little));
            if (size > rest.len) return error.MalformedDirectory;
            const entry = p.Stat.decode(rest[0..size]) catch return error.MalformedDirectory;
            try entries.append(a, entry);
            rest = rest[size..];
        }
        return .{ .entries = try entries.toOwnedSlice(a), .bytes = bytes };
    }
};

/// All strings in entries borrow from bytes and survive subsequent RPCs.
pub const Directory = struct {
    entries: []p.Stat,
    bytes: []u8,

    pub fn deinit(dir: *Directory, a: std.mem.Allocator) void {
        a.free(dir.entries);
        a.free(dir.bytes);
        dir.* = undefined;
    }
};

fn printStat(out: *Io.Writer, d: p.Stat) !void {
    var buf: [160]u8 = undefined;
    try out.print("{s}\n", .{p.dirfmt(&buf, d)});
}
fn printName(out: *Io.Writer, name: Str) !void {
    const quoted = for (name) |ch| {
        if (ch <= ' ' or ch == '\'') break true;
    } else name.len == 0;
    if (quoted) try out.writeByte('\'');
    for (name) |ch| {
        if (ch == '\'') try out.writeByte(ch);
        try out.writeByte(ch);
    }
    if (quoted) try out.writeByte('\'');
    try out.writeByte('\n');
}
const Options = struct {
    operation: Operation,
    address: Str,
    aname: Str = "",
    debug: bool = false,
    lines: bool = false,
    preserve_cr: bool = false,
    directory: bool = false,
    long: bool = false,
    now: i64 = 0,
    zone: ?Str = null,
    mark_directories: bool = false,
    sort: bool = true,
    time: bool = false,
};
fn before(time: bool, a: p.Stat, b: p.Stat) bool {
    if (time) return a.mtime < b.mtime;
    return std.mem.order(u8, a.name, b.name) == .lt;
}
const calendar = @import("calendar.zig");

fn digits(n: u64) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}

fn listEntries(io: Io, entries: []const p.Stat, opts: Options, out: *Io.Writer) !void {
    var uid: usize = 0;
    var gid: usize = 0;
    var length: usize = 0;
    if (opts.long) for (entries) |d| {
        uid = @max(uid, d.uid.len);
        gid = @max(gid, d.gid.len);
        length = @max(length, digits(d.length));
    };
    for (entries) |d| {
        if (opts.long) {
            // 9p ls reports mounted entries as type M, device zero.
            try out.print("{s} M 0 {s}", .{ p.dirmodefmt(d.mode), d.uid });
            try out.splatByteAll(' ', uid + 1 - d.uid.len);
            try out.writeAll(d.gid);
            try out.splatByteAll(' ', gid + 1 - d.gid.len + length - digits(d.length));
            const civil = if (@import("builtin").os.tag == .windows and opts.zone == null)
                calendar.Civil.localTime(io, null, d.mtime)
            else
                calendar.Civil.fromSeconds(d.mtime, calendar.Zone.lookup(opts.zone orelse "", d.mtime));
            try out.print("{d} {s} {d:>2} ", .{ d.length, calendar.months[civil.month - 1][0..3], civil.day });
            if (opts.now - d.mtime < 180 * 86400) {
                try out.print("{d:0>2}:{d:0>2} ", .{ civil.time.getHoursIntoDay(), civil.time.getMinutesIntoHour() });
            } else try out.print("{d:>5} ", .{@as(u32, @intCast(civil.year))});
        }
        if (opts.mark_directories) {
            try out.print("{s}{s}\n", .{ d.name, if (d.mode & 0x80000000 != 0) "/" else "" });
        } else try printName(out, d.name);
    }
}

fn list(io: Io, c: *Client, a: std.mem.Allocator, opts: Options, out: *Io.Writer) !void {
    const info = try c.stat();
    if (opts.directory or info.mode & 0x80000000 == 0) return listEntries(io, &.{info}, opts, out);
    try c.open(0);
    var file = c.file();
    var dir = try file.dirReadAll(a);
    defer dir.deinit(a);
    if (opts.sort) std.mem.sort(p.Stat, dir.entries, opts.time, before);
    try listEntries(io, dir.entries, opts, out);
}
// 9p con keeps a read in flight while writing to the same fid. A single
// event loop serializes sends and advances the shared offset on each reply.
fn console(io: Io, c: *Client, preserve_cr: bool, out: *Io.Writer) !void {
    try c.open(2);
    var input: [4096]u8 = undefined;
    var response: [capacity]u8 = undefined;
    const Result = union(enum) { local: anyerror!usize, remote: anyerror!Msg };
    var results: [2]Result = undefined;
    var tasks = Io.Select(Result).init(io, &results);
    defer tasks.cancelDiscard();
    var offset: u64 = 0;
    var read_tag = try c.send(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit }, null);
    var write_tag: ?u16 = null;
    var pending: usize = 0;
    try tasks.concurrent(.local, consoleInput, .{ io, input[0..c.unit] });
    try tasks.concurrent(.remote, receive, .{ c.reader, response[0..c.limit] });
    while (true) switch (try tasks.await()) {
        .local => |result| {
            pending = try result;
            if (pending == 0 or input[0] == 0x12) return;
            write_tag = try c.send(.{ .kind = .Twrite, .fid = c.fid, .offset = offset, .data = input[0..pending] }, read_tag);
        },
        .remote => |result| {
            const r = result catch |err| if (err == error.EndOfStream) return else return err;
            if (c.debug) Client.trace("->", &r);
            if (r.tag == read_tag) {
                if (r.kind == .Rerror) return;
                if (r.kind != .Rread) return error.UnexpectedReply;
                if (r.data.len == 0) return;
                if (r.data.len > c.unit) return error.InvalidLength;
                offset += r.data.len;
                if (preserve_cr) {
                    try out.writeAll(r.data);
                } else {
                    var lines = std.mem.splitScalar(u8, r.data, '\r');
                    while (lines.next()) |chunk| try out.writeAll(chunk);
                }
                try out.flush();
                read_tag = try c.send(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit }, write_tag);
            } else if (r.tag == write_tag) {
                switch (r.kind) {
                    .Rerror => std.debug.print("write: {s}\n", .{r.ename}),
                    .Rwrite => {
                        if (r.count > pending) return error.InvalidLength;
                        if (r.count != pending) std.debug.print("write: short write\n", .{});
                        offset += r.count;
                    },
                    else => return error.UnexpectedReply,
                }
                write_tag = null;
                try tasks.concurrent(.local, consoleInput, .{ io, input[0..c.unit] });
            } else return error.InvalidTag;
            try tasks.concurrent(.remote, receive, .{ c.reader, response[0..c.limit] });
        },
    };
}

fn consoleInput(io: Io, buf: []u8) anyerror!usize {
    return Io.File.stdin().readStreaming(io, &.{buf}) catch |err| if (err == error.EndOfStream) 0 else err;
}

fn receive(reader: *Io.Reader, frame: []u8) anyerror!Msg {
    return try @import("lib9p.zig").receive(reader, frame) orelse error.EndOfStream;
}

fn transfer(io: Io, a: std.mem.Allocator, c: *Client, opts: Options, out: *Io.Writer) !void {
    try c.open(switch (opts.operation) {
        .read => 0,
        .write => 17,
        .rdwr => 2,
        else => unreachable,
    });
    try streamData(io, a, c, opts, out);
}
fn streamData(io: Io, a: std.mem.Allocator, c: *Client, opts: Options, out: *Io.Writer) !void {
    var offset: u64 = 0;
    var buf: [4096]u8 = undefined;
    if (opts.operation == .read) {
        while (true) {
            const data = try c.read(offset);
            if (data.len == 0) return;
            try out.writeAll(data);
            try out.flush();
            offset += data.len;
        }
    }
    if (opts.lines or opts.operation == .rdwr) {
        var input = Io.File.stdin().readerStreaming(io, &buf);
        var record = Io.Writer.Allocating.init(a);
        defer record.deinit();
        const quiet = c.quiet;
        c.quiet = true;
        defer c.quiet = quiet;
        var wrote = false;
        while (true) {
            if (opts.operation == .rdwr) {
                offset = 0;
                if (c.read(0)) |data| {
                    try out.print("{s}\n", .{data});
                    try out.flush();
                    offset = data.len;
                } else |err| switch (err) {
                    error.Remote => std.debug.print("read: {s}\n", .{c.remote_error}),
                    else => return err,
                }
            }
            const line = try nextLine(&input.interface, &record, opts.lines) orelse break;
            wrote = true;
            c.writeAt(&offset, line) catch |err| switch (err) {
                error.Remote => std.debug.print("write: {s}\n", .{c.remote_error}),
                error.ShortWrite => std.debug.print("write: short write\n", .{}),
                else => return err,
            };
        }
        if (opts.operation == .rdwr or wrote) return;
    } else while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch |err| if (err == error.EndOfStream) break else return err;
        try c.write(offset, buf[0..n]);
        offset += n;
    }
    if (offset == 0) try c.write(0, "");
}
/// A mounted connection. Keep its address stable until close.
pub const Session = struct {
    const windows = @import("builtin").os.tag == .windows;
    const Pipe = struct { file: Io.File, in: Io.File.Reader, out: Io.File.Writer };
    pipe: if (windows) ?Pipe else void = if (windows) null else {},
    stream: Io.net.Stream,
    rb: [capacity]u8,
    wb: [capacity]u8,
    input: Io.net.Stream.Reader,
    output: Io.net.Stream.Writer,
    client: Client,

    /// Dial and negotiate only. Use Multiplexer.auth, attach and setRoot
    /// to establish a root after the caller's authentication exchange.
    pub fn init(s: *Session, io: Io, address: Str, debug: bool) !void {
        try s.openTransport(io, address, debug);
        errdefer s.close(io);
        try s.client.negotiate();
    }

    /// Set up the transport before mounting, for clients that customize
    /// the version exchange or its diagnostics.
    pub fn openTransport(s: *Session, io: Io, address: Str, debug: bool) !void {
        if (windows) {
            s.pipe = null;
            if (std.mem.startsWith(u8, address, "unix!")) {
                const f = @import("win9pipe.zig").connect(io, address[5..]) catch |err| {
                    // Explicit AF_UNIX endpoints are still usable on targets
                    // with socket support. Never bypass a failed owner check.
                    if (Io.net.has_unix_sockets and err == error.FileNotFound)
                        return s.openSocket(io, address, debug);
                    return err;
                };
                s.pipe = .{ .file = f, .in = f.readerStreaming(io, &s.rb), .out = f.writerStreaming(io, &s.wb) };
                s.client = .{ .reader = &s.pipe.?.in.interface, .writer = &s.pipe.?.out.interface, .debug = debug, .root_fid = p.nofid };
                return;
            }
        }
        try s.openSocket(io, address, debug);
    }

    fn openSocket(s: *Session, io: Io, address: Str, debug: bool) !void {
        s.stream = try dial(io, address);
        s.input = s.stream.reader(io, &s.rb);
        s.output = s.stream.writer(io, &s.wb);
        s.client = .{ .reader = &s.input.interface, .writer = &s.output.interface, .debug = debug, .root_fid = p.nofid };
    }

    pub fn readError(s: *const Session) ?anyerror {
        if (windows) if (s.pipe) |*pipe| return pipe.in.err;
        return s.input.err;
    }

    /// Dial a service in the caller's namespace and negotiate without
    /// attaching. The caller owns the session and must close it.
    pub fn nsinit(s: *Session, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str) !void {
        var buf: [64]u8 = undefined;
        const user = @import("environment.zig").getuser(io, &buf);
        const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
        defer a.free(ns);
        const path = try std.fs.path.join(a, &.{ ns, name });
        defer a.free(path);
        const address = try std.fmt.allocPrint(a, "unix!{s}", .{path});
        defer a.free(address);
        try s.init(io, address, false);
    }

    pub fn nsmount(s: *Session, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, aname: ?Str) !void {
        try s.nsinit(io, a, env, name);
        errdefer s.close(io);
        var buf: [64]u8 = undefined;
        s.client.root_fid = 0;
        s.client.fid = 1;
        try s.client.attachRoot(@import("environment.zig").getuser(io, &buf), aname orelse "");
    }

    /// Close the returned file before closing its session. On failure
    /// all allocated fids and the transport are released here.
    pub fn nsopen(s: *Session, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, aname: ?Str, path: Str, mode: u8) !File {
        try s.nsmount(io, a, env, name, aname);
        errdefer s.close(io);
        return s.client.openAndUnmount(path, mode);
    }

    pub fn connect(s: *Session, io: Io, address: Str, user: Str, aname: Str, debug: bool) !void {
        try s.connectAt(io, address, user, aname, debug, 1);
    }

    fn connectAt(s: *Session, io: Io, address: Str, user: Str, aname: Str, debug: bool, root_fid: u32) !void {
        try s.init(io, address, debug);
        errdefer s.close(io);
        s.client.root_fid = root_fid;
        s.client.fid = root_fid + 1;
        try s.client.attachRoot(user, aname);
    }
    pub fn close(s: *Session, io: Io) void {
        if (windows) if (s.pipe) |*pipe| return pipe.file.close(io);
        s.stream.close(io);
    }

    /// Exchange the current walked fid for an SCM_RIGHTS descriptor.
    /// A successful Ropenfd consumes the fid even if descriptor receipt fails.
    pub fn openFd(s: *Session, io: Io, mode: u8) !Io.File {
        const fdpass = @import("openfd.zig");
        if (!fdpass.supported) return error.Unsupported;
        // Read exactly the Ropenfd frame. Buffered read-ahead would swallow
        // the following control byte and discard its SCM_RIGHTS descriptor.
        s.input = s.stream.reader(io, &.{});
        defer s.input = s.stream.reader(io, &s.rb);
        const c = &s.client;
        _ = c.call(.{ .kind = .Topenfd, .fid = c.fid, .mode = mode & ~@as(u8, 32) }) catch |err| {
            if (err == error.Remote) c.file().close();
            return err;
        };
        return fdpass.receive(io, s.stream);
    }
};
fn transferDescriptor(io: Io, session: *Session, read: bool, out: *Io.Writer) !void {
    const file = try session.openFd(io, if (read) 0 else 17);
    defer file.close(io);
    const source = if (read) file else Io.File.stdin();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = source.readStreaming(io, &.{&buf}) catch |err| if (err == error.EndOfStream) return else return err;
        if (read) {
            try out.writeAll(buf[0..n]);
            try out.flush();
        } else try file.writeStreamingAll(io, buf[0..n]);
    }
}

fn execute(io: Io, a: std.mem.Allocator, user: Str, opts: Options, path: Str, out: *Io.Writer) !void {
    if ((opts.operation == .readfd or opts.operation == .writefd) and !std.mem.startsWith(u8, opts.address, "unix!")) return error.Unsupported;
    var session: Session = undefined;
    try session.connectAt(io, opts.address, user, opts.aname, opts.debug, 0);
    defer session.close(io);
    const c = &session.client;
    if (opts.operation == .create) {
        const parts = std.mem.cutScalarLast(u8, path, '/') orelse .{ "", path };
        try c.walk(parts[0]);
        _ = try c.call(.{ .kind = .Tcreate, .fid = c.fid, .name = parts[1], .perm = 0o666 });
    } else {
        try c.walk(path);
        switch (opts.operation) {
            .rm => {
                _ = try c.call(.{ .kind = .Tremove, .fid = c.fid });
                return;
            },
            .readfd, .writefd => return transferDescriptor(io, &session, opts.operation == .readfd, out),
            .con => return console(io, c, opts.preserve_cr, out),
            .ls => try list(io, c, a, opts, out),
            .stat => try printStat(out, try c.stat()),
            .read, .write, .rdwr => try transfer(io, a, c, opts, out),
            .create => unreachable,
        }
    }
    _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
}
pub fn run(io: Io, a: std.mem.Allocator, user: Str, namespace: ?Str, display: ?Str, argv: Args, out: *Io.Writer) !u8 {
    return runWithZone(io, a, user, namespace, display, null, argv, out);
}
pub fn runWithZone(io: Io, a: std.mem.Allocator, user: Str, namespace: ?Str, display: ?Str, timezone: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var opts = Options{ .operation = .ls, .address = "" };
    var args = argv;
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        const flag = args[0];
        args = args[1..];
        if (eq(flag, "-n")) continue;
        if (eq(flag, "-D")) {
            opts.debug = true;
            continue;
        }
        if (args.len == 0) return error.Usage;
        if (eq(flag, "-a")) opts.address = args[0] else if (eq(flag, "-A")) opts.aname = args[0] else return error.Usage;
        args = args[1..];
    }
    if (args.len == 0) return error.Usage;
    opts.operation = std.meta.stringToEnum(Operation, args[0]) orelse return error.Usage;
    args = args[1..];
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        if (eq(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |flag| {
            if (opts.operation == .write and flag == 'l') {
                opts.lines = true;
            } else if (opts.operation == .con and flag == 'r') {
                opts.preserve_cr = true;
            } else if (opts.operation == .ls) switch (flag) {
                'd' => opts.directory = true,
                'l' => opts.long = true,
                'n' => opts.sort = false,
                't' => opts.time = true,
                else => return error.Usage,
            } else return error.Usage;
        }
        args = args[1..];
    }
    if (args.len == 0 and opts.operation == .ls) args = &.{"."};
    if (args.len == 0 or (args.len != 1 and opts.operation != .ls and opts.operation != .rm and opts.operation != .create)) return error.Usage;
    var zone: ?[]u8 = null;
    defer if (zone) |bytes| a.free(bytes);
    if (opts.long) {
        opts.now = Io.Timestamp.now(io, .real).toSeconds();
        if (@import("builtin").os.tag != .windows or timezone != null) {
            zone = Io.Dir.cwd().readFileAlloc(io, timezone orelse "/etc/localtime", a, .limited(65536)) catch null;
            opts.zone = zone orelse "";
        }
    }
    var status: u8 = 0;
    for (args) |path| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var options = opts;
        var remote: Str = path;
        if (opts.address.len == 0) {
            const ns = try @import("namespace.zig").getns(io, arena.allocator(), user, namespace, display);
            const parts = std.mem.cutScalar(u8, path, '/') orelse .{ path, "" };
            const endpoint = try std.fs.path.join(arena.allocator(), &.{ ns, parts[0] });
            options.address = try std.fmt.allocPrint(arena.allocator(), "unix!{s}", .{endpoint});
            remote = parts[1];
        }
        execute(io, arena.allocator(), user, options, remote, out) catch |err| {
            switch (err) {
                error.Remote => {},
                error.MalformedDirectory => std.debug.print("dirreadall {s}: malformed directory contents\n", .{path}),
                else => std.debug.print("9p: {s}: {s}\n", .{ path, @errorName(err) }),
            }
            status = 1;
        };
    }
    return status;
}

fn nextLine(reader: *Io.Reader, record: *Io.Writer.Allocating, keep_newline: bool) !?Str {
    record.clearRetainingCapacity();
    const len = try reader.streamDelimiterEnding(&record.writer, '\n');
    if (reader.seek != reader.end) {
        reader.toss(1);
        if (keep_newline) try record.writer.writeByte('\n');
    } else if (len == 0) return null;
    // Brdstr consumes the full line. The line-oriented commands then
    // send strlen(line) bytes, even when that is a zero-length write.
    return std.mem.sliceTo(record.written(), 0);
}

test "line mode preserves empty lines and unterminated input" {
    var input = Io.Reader.fixed("\nabc\nlast");
    var result = Io.Writer.Allocating.init(std.testing.allocator);
    defer result.deinit();
    try std.testing.expectEqualStrings("\n", (try nextLine(&input, &result, true)).?);
    try std.testing.expectEqualStrings("abc", (try nextLine(&input, &result, false)).?);
    try std.testing.expectEqualStrings("last", (try nextLine(&input, &result, true)).?);
    try std.testing.expect((try nextLine(&input, &result, true)) == null);
}

fn serveTestPeer(io: Io, stream: Io.net.Stream) !void {
    defer stream.close(io);
    var rb: [capacity]u8 = undefined;
    var wb: [capacity]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    try @import("ramfs.zig").serve(io, std.testing.allocator, "tester", &reader.interface, &writer.interface, false);
}

test "9P client and ramfs interoperate over a loopback stream" {
    const io = std.testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    var live = true;
    defer if (live) stream.close(io);
    const peer = try listener.accept(io);
    var server = io.concurrent(serveTestPeer, .{ io, peer }) catch |err| {
        peer.close(io);
        return err;
    };
    defer {
        stream.close(io);
        live = false;
        server.await(io) catch |err| std.debug.panic("server failed: {s}", .{@errorName(err)});
    }
    var rb: [capacity]u8 = undefined;
    var wb: [capacity]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    var c = Client{ .reader = &reader.interface, .writer = &writer.interface };
    try c.mount("tester", "");
    try c.walk("file");
    try c.open(2);
    const payload: [5000]u8 = @splat(120);
    try c.write(0, &payload);
    try std.testing.expectEqual(5000, (try c.stat()).length);
    try std.testing.expectEqualStrings(payload[0..4096], try c.read(0));
    try std.testing.expectEqualStrings(payload[4096..], try c.read(4096));
    var cursor = c.file();
    try std.testing.expectEqual(4998, try cursor.seek(-2, .end));
    var tail: [3]u8 = undefined;
    try std.testing.expectEqual(2, try cursor.readn(&tail));
    try std.testing.expectEqualStrings("xx", tail[0..2]);
    cursor.close();
    var changes = p.Stat.nulldir();
    changes.length = 5;
    try c.wstatPath("file", changes);
    var storage: [128]u8 = undefined;
    const info = try c.statPath("file", &storage);
    try c.access("file", 4);
    try std.testing.expectEqualStrings("file", info.name);
    try std.testing.expectEqual(5, info.length);

    var shared: Multiplexer = undefined;
    try shared.init(io, std.testing.allocator, &c);
    defer shared.deinit();
    const clone = try shared.walk(".");
    try std.testing.expectEqual(c.root_qid, clone.qid);
    clone.close();
    var created = try shared.create("new", 2, 0o666);
    const id = created.fid;
    try std.testing.expectEqual(3, try created.write("xyz"));
    created.close();
    var opened = try shared.open("new", 0);
    try std.testing.expectEqual(id, opened.fid);
    try std.testing.expectEqual(0, opened.offset);
    try std.testing.expectEqual(3, try opened.read(&tail));
    try std.testing.expectEqualStrings("xyz", &tail);
    opened.close();
    try shared.remove("new");
}

// Keep the parent fid for Tcreate. Only an explicit missing leaf permits
// creation. A failed parent walk, denied access or broken connection does not.
fn netWalk(c: *Client, path: Str) !bool {
    if (path.len == 0 or path[path.len - 1] == '/') {
        try c.walk(path);
        return true;
    }
    const parts = std.mem.cutScalarLast(u8, path, '/') orelse .{ "", path };
    try c.walk(parts[0]);
    var walk = Msg{ .kind = .Twalk, .fid = c.fid, .newfid = c.fid + 1, .nwalk = 1 };
    walk.names[0] = parts[1];
    const reply = try c.exchange(walk);
    if (reply.kind == .Rerror) {
        if (eq(reply.ename, "file does not exist") or eq(reply.ename, "not found") or eq(reply.ename, "no such file or directory")) return false;
        return error.Remote;
    }
    if (reply.nwalk != 1) return error.PartialWalk;
    c.fid += 1;
    c.walked = .{ .fid = c.fid, .qid = reply.qids[0] };
    return true;
}

fn netOpenWrite(c: *Client, path: Str) !void {
    if (try netWalk(c, path)) {
        if ((try c.stat()).mode & 0x80000000 != 0) return error.IsDir;
        return c.open(17);
    }
    const leaf = if (std.mem.cutScalarLast(u8, path, '/')) |parts| parts[1] else path;
    if (eq(leaf, ".") or eq(leaf, "..")) return error.BadName;
    const reply = try c.call(.{ .kind = .Tcreate, .fid = c.fid, .name = leaf, .mode = 1, .perm = 0o666 });
    if (reply.iounit != 0) c.unit = @min(c.unit, reply.iounit);
}

/// Fetch an Acme buffer from a named service, using the walked fid for
/// both the type check and the read. Return true for a directory.
pub fn fetchBuffer(io: Io, a: std.mem.Allocator, user: Str, address: Str, path: Str, out: *Io.Writer) !bool {
    var s: Session = undefined;
    try s.connect(io, address, user, "", false);
    defer s.close(io);
    const c = &s.client;
    if (!try netWalk(c, path)) return error.MissingLeaf;
    const directory = (try c.stat()).mode & 0x80000000 != 0;
    if (directory) {
        var names = Io.Writer.Allocating.init(a);
        defer names.deinit();
        try list(io, c, a, .{ .address = address, .operation = .ls, .mark_directories = true }, &names.writer);
        try @import("columns.zig").arrange(a, names.written(), out);
    } else try transfer(io, a, c, .{ .address = address, .operation = .read }, out);
    _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    return directory;
}

pub fn putBuffer(io: Io, user: Str, address: Str, path: Str, bytes: Str) !void {
    var s: Session = undefined;
    try s.connect(io, address, user, "", false);
    defer s.close(io);
    const c = &s.client;
    try netOpenWrite(c, path);
    if (bytes.len != 0) try c.write(0, bytes);
    _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
}

/// Prefer posted 9P services before falling back to SFTP.
pub fn netfile(io: Io, alloc: std.mem.Allocator, user: Str, env: *const std.process.Environ.Map, cmd: @import("command.zig").Command, argv: Args, out: *Io.Writer) !u8 {
    const directory = cmd == .netfileget and argv.len != 0 and eq(argv[0], "-d");
    const args = argv[@intFromBool(directory)..];
    if (args.len != 2) {
        std.debug.print("usage: {s}{s} system path\n", .{ @tagName(cmd), if (cmd == .netfileget) " [-d]" else "" });
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    if (args[0].len == 0 or eq(args[0], ".") or eq(args[0], "..") or std.mem.findAny(u8, args[0], "/\\") != null) return error.InvalidService;
    const path = try std.fs.path.join(a, &.{ ns, args[0] });
    const sftp = @import("netfilesftp.zig");
    if (!try sftp.local(io, path))
        return sftp.run(io, a, env, cmd, directory, args[0], path, args[1], null, out);
    const address = try std.fmt.allocPrint(a, "unix!{s}", .{path});
    const opts = Options{ .address = address, .operation = if (directory) .ls else if (cmd == .netfileput) .write else .read, .mark_directories = directory };
    if (cmd == .netfilestat) {
        var session: Session = undefined;
        try session.connect(io, address, user, "", false);
        defer session.close(io);
        const c = &session.client;
        c.quiet = true;
        c.walk(args[1]) catch |err| switch (err) {
            error.Remote, error.PartialWalk => {
                try out.writeAll("nonexistent\n");
                return 0;
            },
            else => return err,
        };
        const stat = try c.stat();
        try out.writeAll(if (stat.mode & 0x80000000 != 0) "directory\n" else "file\n");
        _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    } else if (cmd == .netfileput) {
        var session: Session = undefined;
        try session.connect(io, address, user, "", false);
        defer session.close(io);
        const c = &session.client;
        try netOpenWrite(c, args[1]);
        try streamData(io, a, c, opts, out);
        _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    } else execute(io, a, user, opts, args[1], out) catch |err| {
        if (err != error.Remote) std.debug.print("{s}: {s}\n", .{ @tagName(cmd), @errorName(err) });
        return 1;
    };
    return 0;
}

test "9p ls long mode bits, column widths, quoting and exact six-month cutoff" {
    const t = std.testing;
    const entries = [_]p.Stat{
        .{ .mode = 0xa00001ed, .uid = "a", .gid = "team", .length = 5, .mtime = 0, .name = "a b" },
        .{ .mode = 0x42000180, .uid = "bee", .gid = "g", .length = 109, .mtime = 3660, .name = "ali's" },
    };
    var buf = Io.Writer.Allocating.init(t.allocator);
    defer buf.deinit();
    try listEntries(t.io, &entries, .{ .operation = .ls, .address = "", .long = true, .now = 180 * 86400, .zone = "" }, &buf.writer);
    try t.expectEqualStrings("dlrwxr-xr-x M 0 a   team   5 Jan  1  1970 'a b'\naLrw------- M 0 bee g    109 Jan  1 01:01 'ali''s'\n", buf.written());
}

test "console skips a pending tag across wraparound" {
    var client = Client{ .reader = undefined, .writer = undefined, .tag = p.notag - 1 };
    try std.testing.expectEqual(p.notag - 1, client.nextTag(0));
    try std.testing.expectEqual(1, client.nextTag(0));
    try std.testing.expectEqual(2, client.nextTag(null));
}

test "9p write -l and rdwr consume complete records past embedded NULs" {
    const t = std.testing;
    var input = Io.Reader.fixed("ab\x00cd\n\x00xyz\nend");
    var result = Io.Writer.Allocating.init(t.allocator);
    defer result.deinit();
    try t.expectEqualStrings("ab", (try nextLine(&input, &result, true)).?);
    try t.expectEqualStrings("", (try nextLine(&input, &result, false)).?);
    try t.expectEqualStrings("end", (try nextLine(&input, &result, true)).?);
    try t.expect((try nextLine(&input, &result, true)) == null);
}

test "lib9pclient file cursor retries short transfers and preserves positional offsets" {
    const t = std.testing;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rread, .data = "ab" },
        .{ .kind = .Rread, .data = "a" },
        .{ .kind = .Rread },
        .{ .kind = .Rread, .data = "abc" },
        .{ .kind = .Rwrite, .count = 2 },
        .{ .kind = .Rwrite, .count = 1 },
        .{ .kind = .Rwrite },
        .{ .kind = .Rwrite, .count = 4 },
        .{ .kind = .Rerror, .ename = "full" },
        .{ .kind = .Rread, .data = "a" },
        .{ .kind = .Rerror, .ename = "bad" },
        .{ .kind = .Rerror, .ename = "bad" },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .limit = 28, .quiet = true };
    var f = c.file();
    c.fid = 3;
    var buf: [6]u8 = undefined;
    try t.expectEqual(3, try f.readn(&buf));
    try t.expectEqualStrings("aba", buf[0..3]);
    try t.expectEqual(2, try f.pread(buf[0..2], 9));
    try t.expectEqual(3, try f.write("abc"));
    try t.expectEqual(0, try f.write(""));
    try t.expectError(error.InvalidOffset, f.seek(-10, .current));
    try t.expectEqual(4, try f.pwrite("abcde", 20));
    try t.expectEqual(6, f.offset);
    try t.expectEqual(1, try f.readn(&buf));
    try t.expectError(error.Remote, f.readn(&buf));
    try t.expectEqual(7, f.offset);
    var wire = Io.Reader.fixed(requests.written());
    var frame: [28]u8 = undefined;
    for ([_]u64{ 0, 2, 3, 9, 3, 5, 6, 20, 24, 6, 7, 7 }, [_]usize{ 4, 4, 3, 2, 3, 1, 0, 4, 1, 4, 4, 4 }) |off, n| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(2, msg.fid);
        try t.expectEqual(off, msg.offset);
        try t.expectEqual(n, if (msg.kind == .Tread) msg.count else msg.data.len);
        if (off == 5) try t.expectEqualStrings("c", msg.data);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient directory reads package records across replies and retain complete results on late errors" {
    const t = std.testing;
    const a = t.allocator;
    var buf: [256]u8 = undefined;
    var d = p.Stat{ .name = "abc", .uid = "x", .gid = "y", .muid = "z" };
    const first = (try d.encode(&buf)).len;
    d.name = "second";
    const both = buf[0 .. first + (try d.encode(buf[first..])).len];
    var replies: [1024]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rread, .data = both[0..17] },
        .{ .kind = .Rread, .data = both[17..] },
        .{ .kind = .Rread },
        .{ .kind = .Rread, .data = both[0..17] },
        .{ .kind = .Rread, .data = both },
        .{ .kind = .Rerror, .ename = "gone" },
        .{ .kind = .Rerror, .ename = "gone" },
        .{ .kind = .Rread, .data = both },
        .{ .kind = .Rread, .data = "bad" },
        .{ .kind = .Rread },
        .{ .kind = .Rread, .data = both },
        .{ .kind = .Rread },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(a);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .unit = 1 };
    var f = c.file();
    var split = try f.dirReadAll(a);
    defer split.deinit(a);
    try t.expectEqual(@as(i64, @intCast(both.len)), f.offset);
    try t.expectError(error.MalformedDirectory, f.dirRead(a));
    try t.expectEqual(@as(i64, @intCast(both.len + 17)), f.offset);
    var partial = try f.dirReadAll(a);
    defer partial.deinit(a);
    try t.expect(!c.quiet);
    c.quiet = true;
    try t.expectError(error.Remote, f.dirReadAll(a));
    try t.expectError(error.MalformedDirectory, f.dirReadAll(a));
    var single = try f.dirRead(a);
    defer single.deinit(a);
    var empty = try f.dirRead(a);
    defer empty.deinit(a);
    try t.expectEqual(0, empty.entries.len);
    for ([_]Directory{ split, partial, single }) |dir| {
        try t.expectEqual(2, dir.entries.len);
        try t.expectEqualStrings("abc", dir.entries[0].name);
        try t.expectEqualStrings("second", dir.entries[1].name);
    }
    var wire = Io.Reader.fixed(requests.written());
    var frame: [capacity]u8 = undefined;
    const read = try receive(&wire, &frame);
    try t.expectEqual(c.limit - 24, read.count);
    try t.expectEqual(17, (try receive(&wire, &frame)).offset);
}

test "9p ls sorts entries split across read replies" {
    const t = std.testing;
    var header: [64]u8 = undefined;
    var buf: [128]u8 = undefined;
    const first = try (p.Stat{ .name = "z" }).encode(&buf);
    const second = try (p.Stat{ .name = "a" }).encode(buf[first.len..]);
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rstat, .stat = try (p.Stat{ .mode = 0x80000000 }).encode(&header) },
        .{ .kind = .Ropen, .iounit = 1 },
        .{ .kind = .Rread, .data = first },
        .{ .kind = .Rread, .data = second[0..1] },
        .{ .kind = .Rread, .data = second[1..] },
        .{ .kind = .Rread },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer };
    var result = Io.Writer.Allocating.init(t.allocator);
    defer result.deinit();
    try list(t.io, &c, t.allocator, .{ .operation = .ls, .address = "" }, &result.writer);
    try t.expectEqualStrings("a\nz\n", result.written());
}

test "lib9pclient access translates mode bits and preserves open errors through clunk" {
    const t = std.testing;
    var replies: [1024]u8 = undefined;
    var len: usize = 0;
    var buf: [128]u8 = undefined;
    const stat = try (p.Stat{ .name = "file" }).encode(&buf);
    for (0..10) |mode| {
        for ([_]Msg{
            .{ .kind = .Rwalk, .nwalk = 1 },
            switch (mode) {
                0 => .{ .kind = .Rstat, .stat = stat },
                9 => .{ .kind = .Rerror, .ename = "permission denied" },
                else => .{ .kind = .Ropen, .iounit = 1 },
            },
            if (mode == 9) .{ .kind = .Rerror, .ename = "clunk error" } else .{ .kind = .Rclunk },
        }) |msg| len += (try msg.encode(replies[len..])).len;
    }
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .quiet = true };
    for (0..9) |mode| try c.access("file", @intCast(mode));
    try t.expectError(error.Remote, c.access("file", 9));
    try t.expectEqualStrings("permission denied", c.remote_error);
    try t.expectEqual(4096, c.unit);
    var wire = Io.Reader.fixed(requests.written());
    for ([_]?u8{ null, 3, 1, 2, 0, 3, 2, 2, 0, 3 }) |mode| {
        try t.expectEqual(.Twalk, (try receive(&wire, &buf)).kind);
        const request = try receive(&wire, &buf);
        if (mode) |m| {
            try t.expectEqual(.Topen, request.kind);
            try t.expectEqual(m, request.mode);
        } else try t.expectEqual(.Tstat, request.kind);
        try t.expectEqual(.Tclunk, (try receive(&wire, &buf)).kind);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient path wstat encodes nulldir and releases the walked fid on failure" {
    const t = std.testing;
    var replies: [128]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rwalk, .nwalk = 1 },
        .{ .kind = .Rerror, .ename = "denied" },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .quiet = true, .fid = 42 };
    var changes = p.Stat.nulldir();
    changes.name = "next\x00ignored";
    changes.length = 5;
    try t.expectError(error.Remote, c.wstatPath("file", changes));
    try t.expectEqualStrings("denied", c.remote_error);
    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    try t.expectEqual(42, (try receive(&wire, &frame)).newfid);
    const request = try receive(&wire, &frame);
    try t.expectEqual(.Twstat, request.kind);
    try t.expectEqual(42, request.fid);
    try t.expectEqual(53, request.stat.len);
    const stat = try p.Stat.decode(request.stat);
    try t.expectEqualStrings("next", stat.name);
    try t.expectEqual(5, stat.length);
    try t.expectEqual(0xffffffff, stat.mode);
    try t.expectEqual(.Tclunk, (try receive(&wire, &frame)).kind);
}

test "lib9pclient walk clunks only after a successful first batch" {
    const t = std.testing;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rwalk, .nwalk = 1 },
        .{ .kind = .Rwalk, .nwalk = p.max_walk },
        .{ .kind = .Rerror, .ename = "not found" },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .quiet = true };
    try t.expectError(error.PartialWalk, c.access("a/b", 0));
    try t.expectError(error.Remote, c.access("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/b", 0));
    try t.expectEqualStrings("not found", c.remote_error);
    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    for ([_]p.Kind{ .Twalk, .Twalk, .Twalk, .Tclunk }, [_]u32{ 1, 1, 2, 2 }) |kind, id| {
        const request = try receive(&wire, &frame);
        try t.expectEqual(kind, request.kind);
        try t.expectEqual(id, request.fid);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient multiplexes concurrent reads and retains independently owned replies" {
    const t = std.testing;
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var rb: [capacity]u8 = undefined;
    var wb: [capacity]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    var base = Client{ .reader = &reader.interface, .writer = &writer.interface, .quiet = true };
    var shared: Multiplexer = undefined;
    try shared.init(io, t.allocator, &base);
    defer shared.deinit();
    var left = shared.client(2);
    var right = shared.client(3);
    try t.expectError(error.Busy, left.mount("tester", ""));
    var peer_rb: [256]u8 = undefined;
    var peer_wb: [256]u8 = undefined;
    var in = peer.reader(io, &peer_rb);
    var out = peer.writer(io, &peer_wb);
    var buf: [256]u8 = undefined;
    var first = try io.concurrent(Client.read, .{ &left, 0 });
    defer _ = first.cancel(io) catch {};
    const a = try receive(&in.interface, &buf);
    var second = try io.concurrent(Client.read, .{ &right, 0 });
    defer _ = second.cancel(io) catch {};
    const b = try receive(&in.interface, &buf);
    try t.expectEqual(0, a.tag);
    try t.expectEqual(1, b.tag);
    try t.expectEqual(2, a.fid);
    try t.expectEqual(3, b.fid);
    for ([_]Msg{
        .{ .kind = .Rread, .tag = b.tag, .data = "b" },
        .{ .kind = .Rread, .tag = a.tag, .data = "a" },
    }) |reply| try @import("lib9p.zig").send(&out.interface, try reply.encode(&buf));
    const l = try first.await(io);
    const r = try second.await(io);
    try t.expectEqualStrings("a", l);
    try t.expectEqualStrings("b", r);
}

test "lib9pclient mux isolates remote and reply type errors while reusing the tag" {
    const t = std.testing;
    var replies: [256]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rread, .tag = 99, .data = "unmatched" },
        .{ .kind = .Rerror, .ename = "denied" },
        .{ .kind = .Rwrite, .count = 1 },
        .{ .kind = .Rread, .data = "ok" },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var base = Client{ .reader = &input, .writer = &requests.writer, .quiet = true };
    var shared: Multiplexer = undefined;
    try shared.init(t.io, t.allocator, &base);
    defer shared.deinit();
    var left = shared.client(2);
    var right = shared.client(3);
    try t.expectError(error.Remote, left.read(0));
    try t.expectError(error.UnexpectedReply, right.read(0));
    try t.expectEqualStrings("ok", try right.read(0));
    right.file().close();
    try t.expectEqualStrings("denied", left.remote_error);
    var wire = Io.Reader.fixed(requests.written());
    var frame: [64]u8 = undefined;
    for ([_]u32{ 2, 3, 3, 3 }) |fid| {
        const request = try receive(&wire, &frame);
        try t.expectEqual(0, request.tag);
        try t.expectEqual(fid, request.fid);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient allocates fid chunks in order and reuses the most recent return" {
    const t = std.testing;
    var base = Client{ .reader = undefined, .writer = undefined, .root_fid = 0 };
    var shared: Multiplexer = undefined;
    try shared.init(t.io, t.allocator, &base);
    defer shared.deinit();
    for (1..35) |n| try t.expectEqual(n, try shared.getFid());
    shared.putFid(33);
    shared.putFid(2);
    try t.expectEqual(2, try shared.getFid());
    try t.expectEqual(33, try shared.getFid());
    try t.expectEqual(64, shared.next_fid);
}

test "lib9pclient returns managed fids after failed walks opens creates and removes" {
    const t = std.testing;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    var walked = Msg{ .kind = .Rwalk, .nwalk = 1 };
    walked.qids[0].path = 55;
    const denied = Msg{ .kind = .Rerror, .ename = "permission denied" };
    for ([_]Msg{
        denied,
        walked,
        denied,
        .{ .kind = .Rclunk },
        walked,
        denied,
        .{ .kind = .Rclunk },
        walked,
        denied,
        walked,
        .{ .kind = .Ropen, .qid = .{ .path = 77 } },
        .{ .kind = .Rerror, .ename = "clunk failed" },
        .{ .kind = .Rwalk },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var base = Client{ .reader = &input, .writer = &requests.writer, .root_fid = 0, .quiet = true };
    var shared: Multiplexer = undefined;
    try shared.init(t.io, t.allocator, &base);
    defer shared.deinit();
    try t.expectError(error.Remote, shared.walk("missing"));
    try t.expectError(error.Remote, shared.open("file", 2));
    try t.expectError(error.Remote, shared.create("dir/new", 1, 0o644));
    try t.expectError(error.Remote, shared.remove("file"));
    var opened = try shared.open("file", 2);
    try t.expectEqual(55, opened.qid.path);
    try t.expectEqual(2, opened.mode.?);
    _ = try opened.seek(88, .start);
    opened.close();
    const clone = try shared.walk(".");
    try t.expectEqual(0, clone.qid.path);
    try t.expectEqual(null, clone.mode);
    try t.expectEqual(0, clone.offset);
    clone.close();

    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    for ([_]p.Kind{
        .Twalk,
        .Twalk,
        .Topen,
        .Tclunk,
        .Twalk,
        .Tcreate,
        .Tclunk,
        .Twalk,
        .Tremove,
        .Twalk,
        .Topen,
        .Tclunk,
        .Twalk,
        .Tclunk,
    }) |kind| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(kind, msg.kind);
        try t.expectEqual(1, if (kind == .Twalk) msg.newfid else msg.fid);
        if (kind == .Tcreate) {
            try t.expectEqualStrings("new", msg.name);
            try t.expectEqual(0o644, msg.perm);
        }
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient fsprint buffers whole runes and rejects incomplete flushes" {
    const t = std.testing;
    var replies: [128]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rwrite, .count = 255 },
        .{ .kind = .Rwrite, .count = 5 },
        .{ .kind = .Rwrite, .count = 2 },
        .{ .kind = .Rerror, .ename = "full" },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .quiet = true };
    var f = c.file();
    try t.expectEqual(0, try f.print("", &.{}));
    try t.expectEqual(0, requests.written().len);
    const prefix: [255]u8 = @splat('x');
    try t.expectEqual(260, try f.vprint("%s%s %d", &.{ .{ .str = &prefix }, .{ .str = "λ" }, .{ .int = 42 } }));
    try t.expectError(error.WriteFailed, f.print("abc", &.{}));
    try t.expectEqual(262, f.offset);
    var wire = Io.Reader.fixed(requests.written());
    var frame: [512]u8 = undefined;
    for ([_]u64{ 0, 255, 260, 262 }, [_]Str{ &prefix, "λ 42", "abc", "c" }) |off, bytes| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(p.Kind.Twrite, msg.kind);
        try t.expectEqual(f.fid, msg.fid);
        try t.expectEqual(off, msg.offset);
        try t.expectEqualStrings(bytes, msg.data);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient auth and attach borrow afids and recycle failed reservations" {
    const t = std.testing;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    const denied = Msg{ .kind = .Rerror, .ename = "no" };
    const root = p.Qid{ .kind = 128, .path = 42 };
    for ([_]Msg{
        .{ .kind = .Rversion, .tag = p.notag, .msize = 8192, .version = "9P2000" },
        denied,
        .{ .kind = .Rauth, .qid = .{ .kind = 8, .path = 7 } },
        denied,
        .{ .kind = .Rattach, .qid = root },
        .{ .kind = .Rclunk },
        .{ .kind = .Rwalk },
        .{ .kind = .Rclunk },
        .{ .kind = .Rclunk },
        .{ .kind = .Rattach, .qid = root },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var base = Client{ .reader = &input, .writer = &requests.writer, .root_fid = p.nofid, .quiet = true };
    try base.negotiate();
    var shared: Multiplexer = undefined;
    try shared.init(t.io, t.allocator, &base);
    defer shared.deinit();
    try t.expectError(error.NoRoot, shared.walk(""));
    try t.expectError(error.Remote, shared.auth("ann", "vol"));
    const auth = try shared.auth("ann", "vol");
    try t.expectEqual(7, auth.qid.path);
    try t.expectError(error.Remote, shared.attach(&auth, "ann", "vol"));
    const attached = try shared.attach(&auth, "ann", "vol");
    auth.close();
    const clone = try attached.walk("");
    try t.expectEqual(root, clone.qid);
    clone.close();
    attached.close();
    (try shared.attach(null, "ann", null)).close();

    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    try t.expectEqual(p.Kind.Tversion, (try receive(&wire, &frame)).kind);
    for ([_]p.Kind{ .Tauth, .Tauth, .Tattach, .Tattach, .Tclunk, .Twalk, .Tclunk, .Tclunk, .Tattach, .Tclunk }, [_]u32{ 0, 0, 1, 1, 0, 1, 0, 1, 1, 1 }, 0..) |kind, id, i| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(kind, msg.kind);
        try t.expectEqual(id, if (kind == .Tauth) msg.afid else msg.fid);
        if (kind == .Tattach or kind == .Tauth) {
            try t.expectEqualStrings("ann", msg.uname);
            try t.expectEqualStrings(if (i == 8) "" else "vol", msg.aname);
            try t.expectEqual(if (i == 8) @as(u32, p.nofid) else 0, msg.afid);
        }
        if (kind == .Twalk) try t.expectEqual(0, msg.newfid);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient fssetroot recycles a replaced root and clunks only the final root" {
    const t = std.testing;
    var replies: [512]u8 = undefined;
    var len: usize = 0;
    var walked = Msg{ .kind = .Rwalk, .nwalk = 1 };
    walked.qids[0] = .{ .kind = 128, .path = 42 };
    for ([_]Msg{
        .{ .kind = .Rauth, .qid = .{ .kind = 8 } },
        .{ .kind = .Rattach, .qid = .{ .kind = 128 } },
        .{ .kind = .Rclunk },
        walked,
        walked,
        .{ .kind = .Rclunk },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var base = Client{ .reader = &input, .writer = &requests.writer, .root_fid = p.nofid, .quiet = true };
    {
        var shared: Multiplexer = undefined;
        try shared.init(t.io, t.allocator, &base);
        defer shared.deinit();
        try t.expect(shared.root() == null);
        const auth = try shared.auth("ann", "vol");
        const attached = try shared.attach(&auth, "ann", "vol");
        auth.close();
        try shared.setRoot(attached);
        try t.expectEqual(attached.fid, shared.root().?.fid);
        try shared.setRoot(try shared.walk("dir"));
        try t.expectEqual(42, shared.root().?.qid.path);
        (try shared.walk("sub")).close();
    }
    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    for ([_]p.Kind{ .Tauth, .Tattach, .Tclunk, .Twalk, .Twalk, .Tclunk, .Tclunk }, [_]u32{ 0, 1, 0, 1, 0, 1, 0 }) |kind, fid| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(kind, msg.kind);
        try t.expectEqual(fid, if (kind == .Tauth) msg.afid else msg.fid);
        if (kind == .Twalk) try t.expectEqual(1 - fid, msg.newfid);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient sessions can install a root or borrow an existing mount" {
    const t = std.testing;
    const Peer = struct {
        fn serve(listener: *Io.net.Server) !void {
            try serveTestPeer(t.io, try listener.accept(t.io));
        }
    };
    const ip = Io.net.IpAddress{ .ip4 = .loopback(0) };
    var listener = try ip.listen(t.io, .{});
    defer listener.deinit(t.io);
    var buf: [64]u8 = undefined;
    const address = try std.fmt.bufPrint(&buf, "tcp!127.0.0.1!{d}", .{listener.socket.address.getPort()});
    for ([_]bool{ false, true }) |mounted| {
        var peer = try t.io.concurrent(Peer.serve, .{&listener});
        errdefer peer.cancel(t.io) catch {};
        {
            var session: Session = undefined;
            if (mounted) try session.connect(t.io, address, "tester", "", false) else try session.init(t.io, address, false);
            defer session.close(t.io);
            {
                var shared: Multiplexer = undefined;
                try shared.init(t.io, t.allocator, &session.client);
                defer shared.deinit();
                if (!mounted) try shared.setRoot(try shared.attach(null, "tester", null));
                try t.expectEqualStrings(".", (try shared.root().?.stat()).name);
                const child = try shared.walk("file");
                defer child.close();
                try t.expectEqualStrings("file", (try child.stat()).name);
            }
            if (mounted) try session.client.access("file", 0);
        }
        try peer.await(t.io);
    }
}

test "lib9pclient namespace mounts attach the local user and nsopen drops the root" {
    if (@import("builtin").os.tag != .windows and !Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    const Tree = @import("lib9p.zig").Tree;
    const Hooks = struct {
        fn attach(call: *Tree.Call) !?Str {
            if (!eq(call.user, call.file.dir.uid)) return "unexpected user";
            if (!eq(call.input.aname, "") and !eq(call.input.aname, "vol")) return "bad attach name";
            if (call.input.fid != 0 or call.input.afid != p.nofid) return "bad attach fid";
            return null;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const ns = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(ns);
    try env.put("NAMESPACE", ns);
    const tree = try Tree.init(t.io, t.allocator, null, null, 0o755, null);
    defer tree.deinit();
    tree.callbacks.attach = Hooks.attach;
    (try tree.root.createfile("item", null, 0o444, null)).closefile();
    var worker = try tree.post("testns", "local", &env);
    defer worker.cancel(t.io) catch {};
    var session: Session = undefined;
    {
        try session.nsinit(t.io, t.allocator, &env, "testns");
        defer session.close(t.io);
        try t.expectEqual(p.nofid, session.client.root_fid);
        try t.expectEqual(8192, session.client.limit);
    }
    {
        try session.nsmount(t.io, t.allocator, &env, "testns", null);
        defer session.close(t.io);
        try t.expectEqual(0, session.client.root_fid);
        try session.client.access("item", 0);
        session.client.unmount();
    }
    const file = try session.nsopen(t.io, t.allocator, &env, "testns", "vol", "item", 0);
    defer session.close(t.io);
    defer file.close();
    try t.expectEqual(p.nofid, session.client.root_fid);
    try t.expectEqual(1, file.fid);
    try t.expectEqual(0, file.mode.?);
    try t.expectEqualStrings("item", (try file.stat()).name);
    const reply = try session.client.exchange(.{ .kind = .Tstat, .fid = 0 });
    try t.expectEqualStrings("unknown fid", reply.ename);
}

test "lib9pclient fsversion bounds replies and restores ordinary tags after a failed renegotiation" {
    const t = std.testing;
    var replies: [256]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rversion, .tag = p.notag, .msize = 8192, .version = "9P2000.u" },
        .{ .kind = .Rversion, .tag = p.notag, .msize = 2048, .version = "9P-extension" },
        .{ .kind = .Rerror, .tag = p.notag, .ename = "no" },
        .{ .kind = .Rattach, .qid = .{ .kind = 128 } },
        .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .quiet = true, .root_fid = 0 };
    try c.negotiate();
    var buf = "9Pext\x00xx".*;
    try t.expectEqual(2048, try c.version(4096, &buf));
    try t.expectEqualStrings("9P-exte\x00", &buf);
    try t.expectError(error.Remote, c.version(1024, &buf));
    try t.expectEqualStrings("no", c.remote_error);
    try t.expectEqualStrings("9P-exte\x00", &buf);
    try t.expectEqual(2048, c.limit);
    try t.expectEqual(2024, c.unit);
    try c.attachRoot("ann", "");
    c.unmount();

    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    for ([_]Str{ "9P2000", "9Pext", "9P-exte" }, [_]u32{ 8192, 4096, 1024 }) |name, size| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(p.Kind.Tversion, msg.kind);
        try t.expectEqual(p.notag, msg.tag);
        try t.expectEqual(size, msg.msize);
        try t.expectEqualStrings(name, msg.version);
    }
    for ([_]p.Kind{ .Tattach, .Tclunk }) |kind| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(kind, msg.kind);
        try t.expectEqual(0, msg.tag);
    }
    try t.expectEqual(0, wire.bufferedLen());
}

test "lib9pclient fsqid follows the final walk batch and survives open" {
    const t = std.testing;
    var replies: [1024]u8 = undefined;
    var len: usize = 0;
    var batch = Msg{ .kind = .Rwalk, .nwalk = p.max_walk };
    for (&batch.qids, 0..) |*qid, i| qid.path = 10 + i;
    var pair = batch;
    pair.nwalk = 2;
    for ([_]Msg{
        pair,  .{ .kind = .Ropen, .qid = .{ .path = 99 } }, .{ .kind = .Rclunk },
        batch, .{ .kind = .Rwalk },                         .{ .kind = .Rclunk },
        batch, .{ .kind = .Rclunk },
    }) |msg| len += (try msg.encode(replies[len..])).len;
    var input = Io.Reader.fixed(replies[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var c = Client{ .reader = &input, .writer = &requests.writer, .root_fid = 0, .root_qid = .{ .path = 42 }, .fid = 1 };
    try c.walk("a/b\x00/ignored");
    try c.open(0);
    try t.expectEqual(11, c.file().qid.path);
    c.file().close();
    try t.expectEqual(0, c.file().qid.path);
    const path = "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/";
    try c.walk(path ++ ".");
    try t.expectEqual(42, c.file().qid.path);
    c.file().close();
    try c.walk(path);
    try t.expectEqual(25, c.file().qid.path);
    c.file().close();
    var wire = Io.Reader.fixed(requests.written());
    var frame: [128]u8 = undefined;
    for ([_]p.Kind{ .Twalk, .Topen, .Tclunk, .Twalk, .Twalk, .Tclunk, .Twalk, .Tclunk }, [_]u16{ 2, 0, 0, 16, 0, 0, 16, 0 }) |kind, count| {
        const msg = try receive(&wire, &frame);
        try t.expectEqual(kind, msg.kind);
        try t.expectEqual(count, msg.nwalk);
        if (kind == .Twalk) try t.expectEqual(@intFromBool(count == 0), msg.fid);
    }
    try t.expectEqual(0, wire.bufferedLen());
}
