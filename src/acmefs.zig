// Acme's 9P window files. Keep byte offsets internally and expose rune
// positions through addr, ctl and event, as in acme(4).
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const lib = @import("lib9p.zig");
const Msg = p.Message;
const Range = @import("regexp.zig").Span;
const zero = Range{ .start = 0, .end = 0 };
const Buffer = std.ArrayList(u8);
const Kind = enum(u8) { root, index, new, dir, ctl, addr, body, tag, data, xdata, rdsel, wrsel, event };
const files = [_]Kind{ .addr, .body, .ctl, .data, .event, .rdsel, .wrsel, .tag, .xdata };
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn runes(bytes: Str) usize {
    var text = bytes;
    var n: usize = 0;
    while (@import("utf.zig").decode(text)) |r| {
        text = text[r.width..];
        n += 1;
    }
    return n;
}
fn failure(s: Str) Msg {
    return .{ .kind = .Rerror, .ename = s };
}
fn slice(data: Str, offset: u64, max: usize) Str {
    const start = @min(offset, data.len);
    return data[start..][0..@min(data.len - start, max)];
}
const Node = struct {
    id: u32 = 0,
    kind: Kind = .root,
    fn directory(n: Node) bool {
        return n.kind == .root or n.kind == .new or n.kind == .dir;
    }
    fn qid(n: Node) p.Qid {
        return .{ .kind = if (n.directory()) 0x80 else 0, .path = (@as(u64, n.id) << 8) | @backingInt(n.kind) };
    }
    fn stat(n: Node, h: *Host) p.Stat {
        return .{ .name = switch (n.kind) {
            .root => "/",
            .dir => h.windows.items[n.id - 1].number,
            else => @tagName(n.kind),
        }, .qid = n.qid(), .uid = h.user, .gid = h.user, .mode = if (n.directory()) 0x80000140 else if (n.kind == .index or n.kind == .rdsel) 0o400 else 0o600 };
    }
};
const Window = struct {
    id: u32,
    number: Str,
    body: Buffer = .empty,
    tag: Buffer = .empty,
    events: Buffer = .empty,
    addr: Range = zero,
    dot: Range = zero,
    dirty: bool = false,
    isdir: bool = false,
    deleted: bool = false,
    readers: usize = 0,
    fn deinit(w: *Window, a: Alloc) void {
        w.tag.deinit(a);
        w.body.deinit(a);
        w.events.deinit(a);
        a.free(w.number);
        a.destroy(w);
    }
    fn rename(w: *Window, a: Alloc, name: Str) !void {
        if (std.mem.indexOfAny(u8, name, "\r\n") != null) return error.BadName;
        w.tag.clearRetainingCapacity();
        try w.tag.appendSlice(a, name);
        try w.tag.appendSlice(a, " Del Snarf | Look Edit ");
        w.isdir = std.mem.endsWith(u8, name, "/");
    }
    fn ctl(w: *Window, out: *Io.Writer, verbose: bool) !void {
        try out.print("{d:>11} {d:>11} {d:>11} {d:>11} {d:>11} ", .{ w.id, runes(w.tag.items), runes(w.body.items), @intFromBool(w.isdir), @intFromBool(w.dirty) });
        if (verbose) try out.print("{d:>11} {s} {d:>11} {d:>11} {d:>11} ", .{ 800, "fixed/unicode.9x15.font", 72, 0, 0 });
    }
    fn control(w: *Window, h: *Host, bytes: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (eq(line, "clean")) w.dirty = false else if (eq(line, "dirty")) w.dirty = true else if (eq(line, "dot=addr")) w.dot = w.addr else if (eq(line, "addr=dot")) w.addr = w.dot else if (eq(line, "delete") or eq(line, "del")) {
                if (eq(line, "del") and w.dirty) return error.Dirty;
                w.deleted = true;
                w.body.clearAndFree(h.a);
                w.tag.clearAndFree(h.a);
                w.events.clearAndFree(h.a);
                h.ready.broadcast(h.io);
            } else if (std.mem.startsWith(u8, line, "name ")) try w.rename(h.a, line[5..]) else if (!eq(line, "show") and !eq(line, "nomark") and !eq(line, "mark")) return error.BadControl;
        }
    }
    fn notify(w: *Window, h: *Host, op: u8, start: usize, end: usize, data: Str) !void {
        if (w.readers == 0) return;
        const text = if (runes(data) >= 256) "" else data;
        var head: [96]u8 = undefined;
        try w.events.appendSlice(h.a, try std.fmt.bufPrint(&head, "F{c}{d} {d} 0 {d} ", .{ op, start, end, runes(text) }));
        try w.events.appendSlice(h.a, text);
        try w.events.append(h.a, '\n');
        h.ready.broadcast(h.io);
    }
    fn edit(w: *Window, h: *Host, where: Range, text: Str) !void {
        const q0 = runes(w.body.items[0..where.start]);
        if (where.start != where.end) try w.notify(h, 'D', q0, q0 + runes(w.body.items[where.start..where.end]), "");
        try w.body.replaceRange(h.a, where.start, where.end - where.start, text);
        if (text.len != 0) try w.notify(h, 'I', q0, q0 + runes(text), text);
        for ([_]*usize{ &w.dot.start, &w.dot.end, &w.addr.start, &w.addr.end }) |pos| {
            if (pos.* >= where.start) pos.* = where.start + text.len + (pos.* -| where.end);
        }
        w.dirty = true;
    }
    fn write(w: *Window, h: *Host, kind: Kind, bytes: Str) !void {
        switch (kind) {
            .ctl => try w.control(h, bytes),
            .addr => w.addr = try @import("sam.zig").resolveAddress(h.a, w.body.items, w.addr, bytes),
            .tag => try w.tag.appendSlice(h.a, bytes),
            .body => try w.edit(h, .{ .start = w.body.items.len, .end = w.body.items.len }, bytes),
            .wrsel => try w.edit(h, w.dot, bytes),
            .data, .xdata => try w.edit(h, w.addr, bytes),
            .event => if (std.mem.startsWith(u8, bytes, "Mx") or std.mem.startsWith(u8, bytes, "MX")) {} else return error.BadEvent,
            else => return error.PermissionDenied,
        }
    }
};

const Host = struct {
    io: Io,
    a: Alloc,
    user: Str,
    windows: std.ArrayList(*Window) = .empty,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    fn deinit(h: *Host) void {
        for (h.windows.items) |w| w.deinit(h.a);
        h.windows.deinit(h.a);
    }
    fn get(h: *Host, id: u32) ?*Window {
        if (id == 0 or id > h.windows.items.len) return null;
        const w = h.windows.items[id - 1];
        return if (w.deleted) null else w;
    }
    fn create(h: *Host, name: Str) !*Window {
        const id: u32 = @intCast(h.windows.items.len + 1);
        const number = try std.fmt.allocPrint(h.a, "{d}", .{id});
        const w = h.a.create(Window) catch |err| {
            h.a.free(number);
            return err;
        };
        w.* = .{ .id = id, .number = number };
        errdefer w.deinit(h.a);
        try w.rename(h.a, name);
        try h.windows.append(h.a, w);
        return w;
    }
    fn session(h: *Host, in: *Io.Reader, out: *Io.Writer) !void {
        var s = Session{ .h = h };
        defer {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            s.reset();
            s.reply.deinit(h.a);
        }
        try lib.serve(h.io, in, out, .{ .mutex = &h.mutex }, &s, Session.dispatch);
    }
};
const Fid = struct { node: Node = .{}, mode: ?u8 = null, dir: lib.DirReader = .{} };
const Listing = struct {
    h: *Host,
    node: Node,
    fn generate(l: Listing, i: usize) ?p.Stat {
        if (l.node.kind == .dir) return if (i < files.len) (Node{ .kind = files[i], .id = l.node.id }).stat(l.h) else null;
        if (l.node.kind != .root) return null;
        if (i < 2) return (Node{ .kind = if (i == 0) .index else .new }).stat(l.h);
        var index: usize = 2;
        for (l.h.windows.items) |w| {
            if (w.deleted) continue;
            if (index == i) return (Node{ .kind = .dir, .id = w.id }).stat(l.h);
            index += 1;
        }
        return null;
    }
};

const Session = struct {
    h: *Host,
    fids: std.AutoHashMapUnmanaged(u32, Fid) = .empty,
    limit: u32 = lib.max_frame,
    buf: [lib.max_frame]u8 = undefined,
    reply: Buffer = .empty,
    fn drop(s: *Session, f: Fid) void {
        if (f.node.kind == .event and f.mode != null) {
            const w = s.h.windows.items[f.node.id - 1];
            w.readers -= 1;
            if (w.readers == 0) w.events.clearRetainingCapacity();
        }
    }
    fn reset(s: *Session) void {
        var it = s.fids.valueIterator();
        while (it.next()) |f| s.drop(f.*);
        s.fids.deinit(s.h.a);
        s.fids = .empty;
    }
    fn step(s: *Session, n: Node, name: Str) !?Node {
        if (!n.directory()) return null;
        if (eq(name, "..")) return .{};
        if (n.kind == .root) {
            if (eq(name, "acme")) return .{};
            if (eq(name, "index")) return .{ .kind = .index };
            if (eq(name, "new")) return .{ .kind = .dir, .id = (try s.h.create("")).id };
            const id = std.fmt.parseInt(u32, name, 10) catch return null;
            if (s.h.get(id) == null) return null;
            return .{ .kind = .dir, .id = id };
        }
        for (files) |kind| if (eq(name, @tagName(kind))) return .{ .kind = kind, .id = n.id };
        return null;
    }
    fn walk(s: *Session, t: *const Msg, from: Fid) !Msg {
        if (from.mode != null) return failure("walk of open file");
        if (t.newfid != t.fid and s.fids.contains(t.newfid)) return failure("duplicate fid");
        var result = Msg{ .kind = .Rwalk };
        var n = from.node;
        for (t.names[0..t.nwalk]) |name| {
            n = try s.step(n, name) orelse return if (result.nwalk == 0) failure("file does not exist") else result;
            result.qids[result.nwalk] = n.qid();
            result.nwalk += 1;
        }
        try s.fids.put(s.h.a, t.newfid, .{ .node = n });
        return result;
    }
    fn read(s: *Session, f: *Fid, t: *const Msg) !Str {
        const buf = s.buf[0..@min(t.count, s.limit - 11)];
        if (buf.len == 0) return "";
        const h = s.h;
        const n = f.node;
        if (n.directory()) return f.dir.read(t.offset, buf, Listing{ .h = h, .node = n }, Listing.generate);
        if (n.kind == .index) {
            var text = Io.Writer.Allocating.init(h.a);
            defer text.deinit();
            for (h.windows.items) |win| {
                if (win.deleted) continue;
                try win.ctl(&text.writer, false);
                try text.writer.print("{s}\n", .{win.tag.items});
            }
            s.reply.clearRetainingCapacity();
            try s.reply.appendSlice(h.a, slice(text.written(), t.offset, buf.len));
            return s.reply.items;
        }
        const w = h.get(n.id) orelse return error.Deleted;
        const body = w.body.items;
        var out = Io.Writer.fixed(&s.buf);
        switch (n.kind) {
            .tag => return slice(w.tag.items, t.offset, buf.len),
            .body => return slice(body, t.offset, buf.len),
            .ctl => try w.ctl(&out, true),
            .addr => try out.print("{d:>11} {d:>11} ", .{ runes(body[0..w.addr.start]), runes(body[0..w.addr.end]) }),
            .data, .xdata => {
                const end = if (n.kind == .data) body.len else w.addr.end;
                const text = body[w.addr.start..end];
                var len = @min(buf.len, text.len);
                while (len != 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
                w.addr.start += len;
                if (n.kind == .data) w.addr.end = w.addr.start;
                return text[0..len];
            },
            .rdsel => return slice(body[w.dot.start..w.dot.end], t.offset, buf.len),
            .event => {
                while (w.events.items.len == 0 and !w.deleted) try h.ready.wait(h.io, &h.mutex);
                const len = @min(w.events.items.len, buf.len);
                @memcpy(buf[0..len], w.events.items[0..len]);
                w.events.replaceRangeAssumeCapacity(0, len, &.{});
                return buf[0..len];
            },
            else => return error.PermissionDenied,
        }
        return slice(out.buffered(), t.offset, buf.len);
    }
    fn dispatch(s: *Session, t: *const Msg, _: Io) !Msg {
        const h = s.h;
        switch (t.kind) {
            .Tversion => {
                s.reset();
                if (t.msize < 256 or !std.mem.startsWith(u8, t.version, "9P2000")) return failure("unknown version");
                s.limit = @min(t.msize, lib.max_frame);
                return .{ .kind = .Rversion, .msize = s.limit, .version = "9P2000" };
            },
            .Tattach => {
                if (s.fids.contains(t.fid)) return failure("duplicate fid");
                try s.fids.put(h.a, t.fid, .{});
                return .{ .kind = .Rattach, .qid = (Node{}).qid() };
            },
            .Tauth => return failure("authentication not required"),
            .Tflush => return .{ .kind = .Rflush },
            else => {},
        }
        const f = s.fids.getPtr(t.fid) orelse return failure("unknown fid");
        const n = f.node;
        if (t.kind == .Tclunk or t.kind == .Tremove) {
            s.drop(f.*);
            _ = s.fids.remove(t.fid);
            return if (t.kind == .Tclunk) .{ .kind = .Rclunk } else failure("permission denied");
        }
        if (n.id != 0 and h.get(n.id) == null) return failure("window deleted");
        switch (t.kind) {
            .Twalk => return s.walk(t, f.*),
            .Tstat => return .{ .kind = .Rstat, .stat = try n.stat(h).encode(&s.buf) },
            .Topen => {
                const mode = t.mode & 3;
                if (f.mode != null or ((n.directory() or n.kind == .index or n.kind == .rdsel) and mode != 0)) return failure("permission denied");
                if (n.kind == .event) h.get(n.id).?.readers += 1;
                f.mode = mode;
                return .{ .kind = .Ropen, .qid = n.qid(), .iounit = s.limit - 24 };
            },
            .Tread => {
                if (f.mode == null or f.mode == 1) return failure("permission denied");
                return .{ .kind = .Rread, .data = s.read(f, t) catch return failure("read failed") };
            },
            .Twrite => {
                if (f.mode != 1 and f.mode != 2) return failure("permission denied");
                const w = h.get(n.id) orelse return failure("window deleted");
                w.write(h, n.kind, t.data) catch |err| return failure(@errorName(err));
                return .{ .kind = .Rwrite, .count = @intCast(t.data.len) };
            },
            else => return failure("permission denied"),
        }
    }
};
pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var h = Host{ .io = io, .a = a, .user = user };
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    defer h.deinit();
    for (args) |arg| {
        if (arg.len > 0 and arg[0] == '-') return error.Usage;
        const path = try std.fs.path.resolve(a, &.{ cwd, arg });
        defer a.free(path);
        const info = try Io.Dir.cwd().statFile(io, path, .{});
        if (info.kind == .directory) {
            const name = try std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, path, "/")});
            defer a.free(name);
            _ = try h.create(name);
        } else {
            const w = try h.create(path);
            const contents = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
            w.body = .fromOwnedSlice(contents);
        }
    }
    try @import("post9p.zig").serve(io, a, user, env, "acme", &h, Host.session);
    return 0;
}
test "selection replacement maps UTF-8 byte offsets to rune addresses" {
    var h = Host{ .a = std.testing.allocator, .io = std.testing.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("test");
    try w.write(&h, .body, "λabcd\n");
    try w.write(&h, .addr, "#1,#4");
    try w.write(&h, .ctl, "dot=addr");
    try std.testing.expectEqualStrings("abc", w.body.items[w.dot.start..w.dot.end]);
    try w.write(&h, .data, "Ω");
    try std.testing.expectEqualStrings("λΩd\n", w.body.items);
    try std.testing.expectEqual(2, runes(w.body.items[0..w.addr.start]));
}
