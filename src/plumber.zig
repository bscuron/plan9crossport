const std = @import("std");
const p = @import("ninep.zig");
const Msg = p.Message;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Rules = @import("plumbrules.zig").Rules;
const Message = @import("plumb.zig").Message;
const post = @import("post9p.zig");
const fdpass = @import("openfd.zig");
const max_frame = 8192 + 24;
const max_buffer = 16 * 1024 * 1024;
const Fid = struct {
    id: usize = 0,
    opened: bool = false,
    mode: u8 = 0,
    buf: std.ArrayList(u8) = .empty,
};
const Hub = struct {
    a: Alloc,
    io: Io,
    user: Str,
    rules: Rules,
    text: Str = "",
    rule_arena: *std.heap.ArenaAllocator,
    home: Str = "",
    root: Str = "",
    writing: bool = false,
    detached: bool = false,
    debug: bool = false,
    descriptors: Io.Group = .init,
    children: Io.Group = .init,
    held: std.AutoHashMapUnmanaged(usize, std.ArrayList(u8)) = .empty,
    rules_lock: Io.Mutex = .init,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    readers: std.ArrayList(*Fid) = .empty,
    // Publish a complete arena at once. Replaying the old declarations
    // first preserves port numbers for existing fids, even on truncation.
    fn reload(h: *Hub, extra: Str, clear: bool) !void {
        var next = std.heap.ArenaAllocator.init(h.a);
        defer next.deinit();
        const a = next.allocator();
        var rules = Rules{ .a = a, .io = h.io, .dir = h.rules.dir };
        try rules.vars.put(a, "home", h.home);
        try rules.vars.put(a, "plan9", h.root);
        var prior = Io.Writer.Allocating.init(a);
        try h.rules.describe(&prior.writer, clear);
        try rules.parse(prior.written(), 0);
        try rules.parse(try a.dupe(u8, extra), 0);
        var text = Io.Writer.Allocating.init(a);
        try text.writer.print("plan9={s}\n\n", .{h.root});
        try rules.describe(&text.writer, false);
        if (text.written().len > max_buffer) return error.TooLarge;
        std.mem.swap(std.heap.ArenaAllocator, h.rule_arena, &next);
        rules.a = h.rule_arena.allocator();
        h.rules = rules;
        h.text = text.written();
    }

    fn update(h: *Hub, f: *Fid, data: Str) !void {
        if (f.buf.items.len + data.len > max_buffer) return error.TooLarge;
        errdefer f.buf.clearRetainingCapacity();
        try f.buf.appendSlice(h.a, data);
        const n = if (data.len == 0) f.buf.items.len else (std.mem.findLast(u8, f.buf.items, "\n\n") orelse return) + 2;
        if (n == 0) return;
        try h.reload(f.buf.items[0..n], false);
        std.mem.copyForwards(u8, f.buf.items[0 .. f.buf.items.len - n], f.buf.items[n..]);
        f.buf.items.len -= n;
    }
    fn trace(h: *const Hub, m: *const Msg) void {
        if (!h.debug) return;
        var buf: [512]u8 = undefined;
        const detail: Str = switch (m.kind) {
            .Tversion, .Rversion => std.fmt.bufPrint(&buf, " msize {d} version '{s}'", .{ m.msize, m.version }) catch "",
            .Tattach => std.fmt.bufPrint(&buf, " fid {d} afid {d} uname {s} aname {s}", .{ m.fid, @as(i32, @bitCast(m.afid)), m.uname, m.aname }) catch "",
            .Twalk => std.fmt.bufPrint(&buf, " fid {d} newfid {d} nwname {d} {s}", .{ m.fid, m.newfid, m.nwalk, m.names[0] }) catch "",
            .Tflush => std.fmt.bufPrint(&buf, " oldtag {d}", .{m.oldtag}) catch "",
            .Topen, .Topenfd => std.fmt.bufPrint(&buf, " fid {d} mode {d}", .{ m.fid, m.mode }) catch "",
            .Tclunk, .Tstat => std.fmt.bufPrint(&buf, " fid {d}", .{m.fid}) catch "",
            .Tread, .Twrite => std.fmt.bufPrint(&buf, " fid {d} offset {d} count {d}", .{ m.fid, m.offset, if (m.kind == .Tread) m.count else m.data.len }) catch "",
            .Rread, .Rwrite => std.fmt.bufPrint(&buf, " count {d}", .{if (m.kind == .Rread) m.data.len else m.count}) catch "",
            .Rerror => std.fmt.bufPrint(&buf, " ename {s}", .{m.ename}) catch "",
            else => "",
        };
        std.debug.print("{s} {s} tag {d}{s}\n", .{ if (@backingInt(m.kind) & 1 == 0) @as(Str, "<=") else "=>", @tagName(m.kind), m.tag, detail });
    }
    fn name(h: *Hub, id: usize) Str {
        return switch (id) {
            0 => ".",
            1 => "rules",
            2 => "send",
            else => h.rules.ports.items[id - 3],
        };
    }
    fn stat(h: *Hub, id: usize) p.Stat {
        return .{ .qid = .{ .kind = if (id == 0) 128 else 0, .path = id }, .mode = switch (id) {
            0 => 0x8000016d,
            1 => 0o600,
            2 => 0o220,
            else => 0o440,
        }, .uid = h.user, .gid = h.user, .muid = h.user, .name = h.name(id) };
    }
    fn find(h: *Hub, name_: Str) ?usize {
        for (1..3 + h.rules.ports.items.len) |i| if (std.mem.eql(u8, h.name(i), name_)) return i;
        return null;
    }
    fn drop(h: *Hub, f: *Fid) void {
        h.rules_lock.lockUncancelable(h.io);
        defer h.rules_lock.unlock(h.io);
        h.close(f);
    }
    fn close(h: *Hub, f: *Fid) void {
        if (f.id == 1 and f.opened and f.mode != 0) {
            h.update(f, "") catch {};
            h.writing = false;
        }
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.readers.items, 0..) |sub, i| if (sub == f) {
            _ = h.readers.swapRemove(i);
            break;
        };
        f.buf.deinit(h.a);
        h.a.destroy(f);
    }
    fn wait(io: Io, process: std.process.Child) Io.Cancelable!void {
        var child = process;
        _ = child.wait(io) catch |err| if (err == error.Canceled) return error.Canceled else return;
    }

    fn launch(h: *Hub, d: Rules.Decision, a: Alloc, id: ?usize, bytes: Str) !void {
        if (d.command.len == 0) return error.NoReader;
        if (d.hold and id == null) return error.NoClientPort;
        const args = try d.arguments(&h.rules, a);
        if (args.len == 0 or args[0].len == 0) return error.InvalidArgument;
        if (d.hold) {
            const entry = try h.held.getOrPut(h.a, id.?);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const queue = entry.value_ptr;
            if (queue.items.len + bytes.len > max_buffer) return error.QueueFull;
            try queue.ensureUnusedCapacity(h.a, bytes.len);
        }
        const child = try std.process.spawn(h.io, .{ .argv = args, .stdin = .ignore, .stdout = if (h.detached) .ignore else .inherit });
        try h.children.concurrent(h.io, wait, .{ h.io, child });
        if (d.hold) h.held.getPtr(id.?).?.appendSliceAssumeCapacity(bytes);
    }

    fn deinit(h: *Hub) void {
        h.children.cancel(h.io);
        h.descriptors.cancel(h.io);
        var it = h.held.valueIterator();
        while (it.next()) |pending| pending.deinit(h.a);
        h.held.deinit(h.a);
        h.readers.deinit(h.a);
    }
    fn deliver(h: *Hub, m: Message, a: Alloc) !void {
        const decision = h.rules.decide(a, m) catch |err| {
            // The original acknowledges explicit destinations that are
            // absent from the port table and has no recipient to notify.
            if (err == error.NoMatch and m.dst.len != 0) return;
            return err;
        };
        const routed = decision.context.msg;
        if (routed.dst.len == 0) return h.launch(decision, a, null, "");
        const id = h.find(routed.dst) orelse return;
        var w = Io.Writer.Allocating.init(a);
        try routed.pack(&w.writer);
        const bytes = w.written();
        try h.mutex.lock(h.io);
        defer h.mutex.unlock(h.io);
        var found = false;
        for (h.readers.items) |f| {
            if (f.id != id) continue;
            if (f.buf.items.len + bytes.len > max_buffer) return error.QueueFull;
            try f.buf.ensureUnusedCapacity(h.a, bytes.len);
            found = true;
        }
        if (!found) return h.launch(decision, a, id, bytes);
        for (h.readers.items) |f| if (f.id == id) {
            f.buf.appendSliceAssumeCapacity(bytes);
        };
        h.ready.broadcast(h.io);
    }
    fn send(h: *Hub, f: *Fid, data: Str) !void {
        if (data.len + f.buf.items.len > max_buffer) return error.TooLarge;
        errdefer f.buf.clearRetainingCapacity();
        try f.buf.appendSlice(h.a, data);
        var rest: Str = f.buf.items;
        var arena = std.heap.ArenaAllocator.init(h.a);
        defer arena.deinit();
        while (rest.len > 0) {
            const msg = Message.unpack(arena.allocator(), &rest) catch |err| if (err == error.Incomplete) break else return err;
            try h.deliver(msg, arena.allocator());
        }
        std.mem.copyForwards(u8, f.buf.items[0..rest.len], rest);
        f.buf.items.len = rest.len;
    }
    fn receive(h: *Hub, f: *Fid, out: []u8) !Str {
        if (out.len == 0) return "";
        try h.mutex.lock(h.io);
        defer h.mutex.unlock(h.io);
        std.debug.assert(f.buf.items.len > 0);
        const n = @min(out.len, f.buf.items.len);
        @memcpy(out[0..n], f.buf.items[0..n]);
        std.mem.copyForwards(u8, f.buf.items[0 .. f.buf.items.len - n], f.buf.items[n..]);
        f.buf.items.len -= n;
        return out[0..n];
    }
};
const Client = struct {
    h: *Hub,
    limit: usize = max_frame,
    fids: std.AutoHashMapUnmanaged(u32, *Fid) = .empty,
    scratch: [max_frame]u8 = undefined,
    // Readers on other ports, writes and flushes must work while a Tread
    // waits. The hub mutex protects the queue and every reader buffer.
    // The send lock serializes replies and all accesses to the fid map.
    pending: std.ArrayList(Pending) = .empty,
    send_lock: Io.Mutex = .init,

    const Pending = struct { reader: *Fid, fid: u32, tag: u16, count: u32 };
    fn queue(c: *Client, t: *const Msg) !bool {
        const h = c.h;
        switch (t.kind) {
            .Tread => {
                if (t.count == 0) return false;
                const f = c.fids.get(t.fid) orelse return false;
                if (!f.opened or f.id < 3) return false;
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                // Don't let a later read consume a newly arrived message
                // until every earlier read on this fid is satisfied.
                if (f.buf.items.len != 0) {
                    for (c.pending.items) |pnd| {
                        if (pnd.fid == t.fid) break;
                    } else return false;
                }
                try c.pending.append(h.a, .{ .reader = f, .fid = t.fid, .tag = t.tag, .count = t.count });
                return true;
            },
            .Tflush, .Tclunk, .Tversion => {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                var i = c.pending.items.len;
                while (i > 0) {
                    i -= 1;
                    const req = c.pending.items[i];
                    const cancel = switch (t.kind) {
                        .Tflush => req.tag == t.oldtag,
                        .Tclunk => req.fid == t.fid,
                        else => true,
                    };
                    if (cancel) _ = c.pending.orderedRemove(i);
                }
            },
            else => {},
        }
        return false;
    }

    fn ready(c: *Client) ?usize {
        for (c.pending.items, 0..) |req, i| if (req.reader.buf.items.len != 0) return i;
        return null;
    }

    fn deliver(c: *Client, out: *Io.Writer) anyerror!void {
        const h = c.h;
        var reply: [max_frame]u8 = undefined;
        while (true) {
            {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                while (c.ready() == null) try h.ready.wait(h.io, &h.mutex);
            }
            // A flush can win until we reserve the wire. After that it
            // must wait for this read reply before responding Rflush.
            try c.send_lock.lock(h.io);
            defer c.send_lock.unlock(h.io);
            const req = blk: {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                const index = c.ready() orelse continue;
                break :blk c.pending.orderedRemove(index);
            };
            const t = Msg{ .kind = .Tread, .tag = req.tag, .fid = req.fid, .count = req.count };
            var r = Msg{ .kind = .Rread, .tag = req.tag };
            try c.handle(&t, &r);
            h.trace(&r);
            try out.writeAll(try r.encode(reply[0..c.limit]));
            try out.flush();
        }
    }

    fn clear(c: *Client) void {
        var it = c.fids.valueIterator();
        while (it.next()) |f| c.h.close(f.*);
        c.fids.clearRetainingCapacity();
    }
    fn add(c: *Client, key: u32, id: usize) !void {
        if (c.fids.contains(key)) return error.Busy;
        const f = try c.h.a.create(Fid);
        errdefer c.h.a.destroy(f);
        f.* = .{ .id = id };
        try c.fids.put(c.h.a, key, f);
    }
    fn dispatch(c: *Client, t: *const Msg, r: *Msg, peer: *?Io.net.Stream) !void {
        if (!fdpass.supported or t.kind != .Topenfd) return c.handle(t, r);
        const h = c.h;
        const streams = try fdpass.pair(h.io);
        errdefer for (streams) |stream| stream.close(h.io);
        var request = t.*;
        request.kind = .Topen;
        try c.handle(&request, r);
        // A successful openfd transfers ownership away from this session
        // and immediately releases the fid number for subsequent walks.
        const f = c.fids.fetchRemove(t.fid).?.value;
        errdefer h.drop(f);
        try h.descriptors.concurrent(h.io, descriptor, .{ h, f, streams[0] });
        peer.* = streams[1];
    }

    fn descriptor(h: *Hub, f: *Fid, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(h.io);
        defer h.drop(f);
        var c = Client{ .h = h };
        defer c.fids.deinit(h.a);
        c.fids.put(h.a, 1, f) catch return;
        if (f.id >= 3) {
            // Observe peer closure even if there is no more port traffic.
            var worker = h.io.concurrent(copyToStream, .{ &c, f, stream }) catch return;
            defer worker.cancel(h.io) catch {};
            var byte: [1]u8 = undefined;
            var buffers = [_][]u8{&byte};
            _ = stream.read(h.io, &buffers) catch return;
            return;
        }
        if (f.mode != 1) {
            c.copyToStream(f, stream) catch return;
            if (f.mode == 0) return;
            stream.shutdown(h.io, .send) catch return;
        }
        var data: [max_frame - 24]u8 = undefined;
        var buffers = [_][]u8{&data};
        while (true) {
            const n = stream.read(h.io, &buffers) catch return;
            if (n == 0) return;
            var reply = Msg{ .kind = .Rwrite };
            c.handle(&.{ .kind = .Twrite, .fid = 1, .data = data[0..n] }, &reply) catch return;
        }
    }

    fn copyToStream(c: *Client, f: *Fid, stream: Io.net.Stream) anyerror!void {
        const h = c.h;
        var out = stream.writer(h.io, &.{});
        var offset: u64 = 0;
        while (true) {
            if (f.id >= 3) {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                while (f.buf.items.len == 0) try h.ready.wait(h.io, &h.mutex);
            }
            var reply = Msg{ .kind = .Rread };
            try c.handle(&.{ .kind = .Tread, .fid = 1, .count = max_frame - 24, .offset = offset }, &reply);
            if (reply.data.len == 0) return;
            try out.interface.writeAll(reply.data);
            offset += reply.data.len;
        }
    }
    fn handle(c: *Client, t: *const Msg, r: *Msg) !void {
        const h = c.h;
        try h.rules_lock.lock(h.io);
        defer h.rules_lock.unlock(h.io);
        switch (t.kind) {
            .Tversion => {
                if (t.msize < 256) return error.BadVersion;
                c.clear();
                c.limit = @min(max_frame, t.msize);
                r.msize = @intCast(c.limit);
                r.version = "9P2000";
                return;
            },
            .Tattach => {
                try c.add(t.fid, 0);
                r.qid = h.stat(0).qid;
                return;
            },
            .Tflush => return,
            else => {},
        }
        const f = c.fids.get(t.fid) orelse return error.BadFid;
        switch (t.kind) {
            .Tclunk => {
                _ = c.fids.remove(t.fid);
                h.close(f);
            },
            .Twalk => {
                if (f.opened) return error.Busy;
                var id = f.id;
                for (t.names[0..t.nwalk]) |part| {
                    if (id != 0) return error.NotDir;
                    if (!std.mem.eql(u8, part, ".") and !std.mem.eql(u8, part, "..")) id = h.find(part) orelse return error.FileNotFound;
                    r.qids[r.nwalk] = h.stat(id).qid;
                    r.nwalk += 1;
                }
                if (t.newfid != t.fid) try c.add(t.newfid, id) else f.id = id;
            },
            .Tstat => r.stat = try h.stat(f.id).encode(&c.scratch),
            .Topen => {
                if (f.opened) return error.Busy;
                const mode = t.mode & 3;
                if (f.id == 1) {
                    if (mode == 3 or t.mode & ~@as(u8, 0x33) != 0) return error.AccessDenied;
                    if (h.writing and (mode != 0 or t.mode & 16 != 0)) return error.WriterBusy;
                    if (t.mode & 16 != 0) try h.reload("", true);
                    if (mode != 0) h.writing = true;
                } else if (mode != @as(u8, @intFromBool(f.id == 2))) return error.AccessDenied;
                f.mode = mode;
                if (f.id >= 3) {
                    try h.mutex.lock(h.io);
                    defer h.mutex.unlock(h.io);
                    try h.readers.append(h.a, f);
                    if (h.held.fetchRemove(f.id)) |pending| f.buf = pending.value;
                }
                f.opened = true;
                r.qid = h.stat(f.id).qid;
                r.iounit = @intCast(c.limit - 24);
            },
            .Twrite => {
                if (!f.opened or f.mode == 0) return error.AccessDenied;
                if (f.id == 1) try h.update(f, t.data) else try h.send(f, t.data);
                r.count = @intCast(t.data.len);
            },
            .Tread => {
                if (!f.opened or f.mode == 1) return error.AccessDenied;
                const n = @min(t.count, c.limit - 24);
                if (f.id == 0) {
                    var off: usize = 0;
                    var used: usize = 0;
                    for (1..3 + h.rules.ports.items.len) |id| {
                        const entry = h.stat(id).encode(c.scratch[used..]) catch break;
                        if (off >= t.offset) {
                            if (used + entry.len > n) break;
                            used += entry.len;
                        }
                        off += entry.len;
                    }
                    r.data = c.scratch[0..used];
                } else if (f.id == 1) {
                    const start = @min(t.offset, h.text.len);
                    const bytes = h.text[start..][0..@min(n, h.text.len - start)];
                    @memcpy(c.scratch[0..bytes.len], bytes);
                    r.data = c.scratch[0..bytes.len];
                } else r.data = try h.receive(f, c.scratch[0..n]);
            },
            else => return error.AccessDenied,
        }
    }
};
fn session(h: *Hub, in: *Io.Reader, stream: *post.SessionWriter) !void {
    const out = post.output(stream);
    var c = Client{ .h = h };
    defer {
        h.rules_lock.lockUncancelable(h.io);
        defer h.rules_lock.unlock(h.io);
        c.clear();
        c.fids.deinit(h.a);
        c.pending.deinit(h.a);
    }
    var worker: ?Io.Future(anyerror!void) = null;
    defer if (worker) |*task| task.cancel(h.io) catch {};
    var buf: [max_frame]u8 = undefined;
    var reply: [max_frame]u8 = undefined;
    while (true) {
        try in.readSliceAll(buf[0..4]);
        const size = std.mem.readInt(u32, buf[0..4], .little);
        if (size < 7 or size > c.limit) return error.BadLength;
        try in.readSliceAll(buf[4..size]);
        const t = try Msg.decode(buf[0..size]);
        h.trace(&t);
        if (@backingInt(t.kind) & 1 != 0) return error.BadRequest;
        try c.send_lock.lock(h.io);
        defer c.send_lock.unlock(h.io);
        if (try c.queue(&t)) {
            if (worker == null) worker = try h.io.concurrent(Client.deliver, .{ &c, out });
            continue;
        }
        var r = Msg{ .kind = @fromBackingInt(@intCast(@backingInt(t.kind) + 1)), .tag = t.tag };
        var peer: ?Io.net.Stream = null;
        defer if (peer) |end| end.close(h.io);
        c.dispatch(&t, &r, &peer) catch |err| {
            r = .{ .kind = .Rerror, .tag = t.tag, .ename = switch (err) {
                error.Canceled => return err,
                error.FileNotFound => "plumb file does not exist",
                error.NoMatch => "couldn't find destination for message",
                error.NoClientPort => "no port for \"client\" rule",
                error.WriterBusy => "file already open",
                error.NoReader => "no start action for plumb message",
                error.AccessDenied => "permission denied",
                else => @errorName(err),
            } };
        };
        try out.writeAll(try r.encode(reply[0..c.limit]));
        try out.flush();
        h.trace(&r);
        if (fdpass.supported) if (peer) |end| try fdpass.send(stream, end);
    }
}
// Re-exec the same command instead of forking a running Zig I/O pool.
// Wait for the child to post its service before the original caller exits.
fn background(io: Io, env: *const std.process.Environ.Map, self: Str, direct: bool, file: Str, debug: bool) !u8 {
    const windows = @import("builtin").os.tag == .windows;
    const flags: Str = if (debug) "-df" else "-f";
    const argv: []const Str = if (direct) &.{ self, "--ready", flags, "-p", file } else &.{ self, "plumber", "--ready", flags, "-p", file };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = if (debug) .inherit else .ignore,
        .environ_map = env,
        .pgid = if (windows) null else 0,
        .create_no_window = true,
    });
    var byte: [1]u8 = undefined;
    var buffers = [_][]u8{&byte};
    const n = child.stdout.?.readStreaming(io, &buffers) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => {
            child.kill(io);
            return err;
        },
    };
    if (n != 1 or byte[0] != '1') {
        _ = try child.wait(io);
        return error.PlumberStartupFailed;
    }
    child.stdout.?.close(io);
    if (windows) {
        std.os.windows.CloseHandle(child.thread_handle);
        std.os.windows.CloseHandle(child.id.?);
    }
    return 0;
}

pub fn run(io: Io, gpa: Alloc, user: Str, env: *const std.process.Environ.Map, self: Str, direct: bool, argv: []const [:0]const u8) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    const dir = try std.fs.path.join(a, &.{ root, "plumb" });
    var path: ?Str = null;
    var foreground = env.get("NOLIBTHREADDAEMONIZE") != null or std.mem.find(u8, env.get("LIBTHREAD") orelse "", "nodaemon") != null;
    var notify = false;
    var debug = false;
    var args = argv;
    while (args.len != 0) {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--ready")) {
            notify = true;
            foreground = true;
            continue;
        }
        if (flag.len < 2 or flag[0] != '-') return error.Usage;
        for (flag[1..], 2..) |letter, i| switch (letter) {
            'd' => debug = true,
            'f' => foreground = true,
            'p' => {
                if (i < flag.len) path = flag[i..] else {
                    if (args.len == 0) return error.Usage;
                    path = args[0];
                    args = args[1..];
                }
                break;
            },
            else => return error.Usage,
        };
    }
    const home = env.get("HOME") orelse ".";
    if (path == null) {
        const config = try std.fs.path.join(a, &.{ home, "lib", "plumbing" });
        if (Io.Dir.cwd().access(io, config, .{})) |_| {
            path = config;
        } else |_| {}
    }
    const file = path orelse try std.fs.path.join(a, &.{ dir, "initial.plumbing" });
    const text = try Io.Dir.cwd().readFileAlloc(io, file, a, .limited(8 * 1024 * 1024));
    var rule_arena = std.heap.ArenaAllocator.init(gpa);
    defer rule_arena.deinit();
    var h = Hub{ .a = gpa, .io = io, .user = user, .rule_arena = &rule_arena, .root = root, .home = home, .rules = .{ .a = a, .io = io, .dir = dir } };
    defer h.deinit();
    try h.reload(text, true);
    if (!foreground) return background(io, env, self, direct, file, debug);
    var service = try @import("post9p.zig").listen(io, gpa, user, env, "plumb");
    defer service.deinit(io);
    h.detached = notify;
    h.debug = debug;
    if (notify) try Io.File.stdout().writeStreamingAll(io, "1");
    try service.run(io, &h, session);
    return 0;
}

test "fragmented messages reach every subscribed fid" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var hub = Hub{ .io = std.testing.io, .a = a, .user = "test", .rule_arena = &arena, .rules = .{ .a = arena.allocator(), .io = std.testing.io, .dir = "" } };
    defer hub.readers.deinit(a);
    try hub.rules.parse("type is text\nplumb to edit\n", 0);
    var client = Client{ .h = &hub };
    defer {
        client.clear();
        client.fids.deinit(a);
    }
    var reply = Msg{ .kind = .Ropen };
    for ([_]u32{ 1, 2 }) |id| {
        try client.add(id, 3);
        try client.handle(&.{ .kind = .Topen, .fid = id }, &reply);
    }
    var send = Fid{ .id = 2 };
    defer send.buf.deinit(a);
    try hub.send(&send, "a\n\n/\ntext\n\n4\na");
    try hub.send(&send, "\x00bc");
    for (hub.readers.items) |reader| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("a\nedit\n/\ntext\n\n4\na\x00bc", try hub.receive(reader, &buf));
    }
}

test "invalid live rule writes preserve the published table" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var hub = Hub{ .io = t.io, .a = t.allocator, .user = "test", .rule_arena = &arena, .root = "/plan9", .rules = .{ .a = arena.allocator(), .io = t.io, .dir = "plumb" } };
    try hub.reload("type is text\nplumb to edit\n", true);
    var writer = Fid{ .id = 1, .opened = true, .mode = 1 };
    defer writer.buf.deinit(t.allocator);
    try hub.reload(hub.text, true);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, hub.text, "plan9="));
    const original = hub.text;
    try t.expectError(error.BadRule, hub.update(&writer, "unsupported is text\nplumb to test\n\n"));
    try t.expectEqualStrings(original, hub.text);
    try t.expectEqual(@as(?usize, null), hub.find("test"));
    try hub.update(&writer, "type is png\nplumb to image\n\n");
    try t.expectEqual(@as(?usize, 3), hub.find("edit"));
    try t.expectEqual(@as(?usize, 4), hub.find("image"));
}
