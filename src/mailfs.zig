// Local mbox storage exposed through the upas/fs 9P hierarchy.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const ram = @import("ramfs.zig");
const mailbox = @import("mailbox.zig");
const eq = std.ascii.eqlIgnoreCase;
fn read(context: *anyopaque, off: u64, buf: []u8) !void {
    const data: *const Str = @ptrCast(@alignCast(context));
    @memcpy(buf, data.*[@intCast(off)..][0..buf.len]);
}
const Tree = struct {
    a: Alloc,
    user: Str,
    entries: std.ArrayList(ram.ImageEntry) = .empty,
    fn add(t: *Tree, parent: usize, name: Str, content: ?Str) !usize {
        const i = t.entries.items.len;
        var entry = ram.ImageEntry{ .parent = parent, .offset = 0, .stat = .{ .name = name, .uid = t.user, .gid = t.user, .muid = t.user, .mode = 0x80000000 | 0o500, .qid = .{ .kind = 128, .path = i } } };
        if (content) |bytes| {
            entry.stat.mode = 0o400;
            entry.stat.qid.kind = 0;
            entry.stat.length = bytes.len;
            const data = try t.a.create(Str);
            data.* = bytes;
            entry.reader = .{ .context = @ptrCast(data), .read = read };
        }
        try t.entries.append(t.a, entry);
        return i;
    }
    fn message(t: *Tree, parent: usize, n: usize, m: *const mailbox.Message) anyerror!void {
        const a = t.a;
        const dir = try t.add(parent, try std.fmt.allocPrint(a, "{d}", .{n}), null);
        var envelope = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
        _ = envelope.next();
        const sender = envelope.next() orelse "";
        const date = std.mem.trim(u8, envelope.rest(), " \t\r\n");
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(m.raw, &digest, .{});
        const disposition = std.mem.sliceTo(m.field("content-disposition"), ';');
        const values = [_]struct { Str, Str }{
            .{ "from", if (m.field("from").len > 0) m.field("from") else sender },
            .{ "to", m.field("to") },
            .{ "cc", m.field("cc") },
            .{ "replyto", m.field("reply-to") },
            .{ "unixdate", date },
            .{ "subject", m.field("subject") },
            .{ "type", m.mime },
            .{ "disposition", if (eq(disposition, "attachment")) "file" else if (eq(disposition, "inline")) "inline" else "" },
            .{ "filename", m.filename },
            .{ "digest", try std.fmt.allocPrint(a, "{x}", .{digest}) },
            .{ "bcc", m.field("bcc") },
            .{ "inreplyto", m.field("in-reply-to") },
            .{ "date", if (m.field("date").len != 0) m.field("date") else date },
            .{ "sender", m.field("sender") },
            .{ "messageid", m.field("message-id") },
            .{ "lines", try std.fmt.allocPrint(a, "{d}", .{std.mem.count(u8, m.rawbody, "\n")}) },
        };
        var info = Io.Writer.Allocating.init(a);
        for (values) |kv| {
            _ = try t.add(dir, kv[0], kv[1]);
            try info.writer.print("{s}\n", .{kv[1]});
        }
        _ = try t.add(dir, "info", info.written());
        _ = try t.add(dir, "rawunix", m.raw);
        _ = try t.add(dir, "raw", m.raw[m.unixheader.len..]);
        _ = try t.add(dir, "unixheader", m.unixheader);
        _ = try t.add(dir, "rawheader", m.header);
        _ = try t.add(dir, "mimeheader", if (parent == 1) "" else m.header);
        _ = try t.add(dir, "header", try mailbox.words(a, m.header));
        _ = try t.add(dir, "rawbody", m.rawbody);
        _ = try t.add(dir, "body", m.body);
        for (m.parts.items, 1..) |*part, i| try t.message(dir, i, part);
    }
};
// Open readers retain an immutable tree. A successful mailbox update
// publishes a replacement only after the new disk contents are durable.
const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    refs: usize = 1,
    bytes: Str,
    messages: []mailbox.Message,
    next: usize,
    image: ram.Image,

    fn release(view: *Snapshot, a: Alloc) void {
        view.refs -= 1;
        if (view.refs == 0) {
            view.arena.deinit();
            a.destroy(view);
        }
    }
};

fn notice(out: *Io.Writer, mount: Str, m: *const mailbox.Message, deleted: bool) !void {
    const plumb = @import("plumb.zig");
    var envelope = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
    _ = envelope.next();
    const fallback = envelope.next() orelse "";
    const sender = if (m.field("from").len != 0) m.field("from") else fallback;
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(m.raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var length: [32]u8 = undefined;
    var attrs = [_]plumb.Attribute{
        .{ .name = "filetype", .value = "mail" },
        .{ .name = "sender", .value = std.mem.sliceTo(std.mem.sliceTo(sender, '\r'), '\n') },
        .{ .name = "length", .value = try std.fmt.bufPrint(&length, "{d}", .{m.raw.len}) },
        .{ .name = "mailtype", .value = if (deleted) "delete" else "new" },
        .{ .name = "date", .value = std.mem.trim(u8, envelope.rest(), " \t\r\n") },
        .{ .name = "digest", .value = &hex },
    };
    var path: [std.fs.max_path_bytes + 48]u8 = undefined;
    const event = plumb.Message{ .src = "mailfs", .dst = "seemail", .wdir = "/mail/fs", .attrs = .fromOwnedSlice(&attrs), .data = try std.fmt.bufPrint(&path, "{s}/mbox/{d}", .{ std.mem.trimEnd(u8, mount, "/"), m.remote_id.? }) };
    try event.pack(out);
}

const Store = struct {
    io: Io,
    a: Alloc,
    path: Str,
    user: Str,
    debug: bool,
    mutex: Io.Mutex = .init,
    current: ?*Snapshot = null,
    stamp: ?Io.File.Stat = null,
    mount: Str = "/mail/fs",
    changed: Io.Condition = .init,
    stopping: std.atomic.Value(bool) = .init(false),

    fn publish(s: *Store, view: *Snapshot) void {
        if (s.current) |old| old.release(s.a);
        s.current = view;
        s.changed.signal(s.io);
    }
    fn build(s: *Store, bytes: Str, removed: []const usize) !*Snapshot {
        const view = try s.a.create(Snapshot);
        errdefer s.a.destroy(view);
        view.* = .{ .arena = .init(s.a), .image = undefined, .messages = undefined, .bytes = undefined, .next = if (s.current) |old| old.next else 1 };
        errdefer view.arena.deinit();
        const a = view.arena.allocator();
        view.bytes = try a.dupe(u8, bytes);
        view.messages = try mailbox.mbox(a, view.bytes);
        var tree = Tree{ .a = a, .user = s.user };
        _ = try tree.add(0, ".", null);
        const box = try tree.add(0, "mbox", null);
        for ([_]usize{ 0, box }) |parent| {
            const ctl = try tree.add(parent, "ctl", "");
            tree.entries.items[ctl].stat.mode = 0o600;
            tree.entries.items[ctl].writer = .{ .context = s, .write = control };
        }
        // Preserve message numbers across deletions and refresh, including
        // repeated identical deliveries. Never recycle a removed number.
        var scratch = std.heap.ArenaAllocator.init(s.a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var previous: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        if (s.current) |old| {
            var it = std.mem.reverseIterator(old.messages);
            while (it.next()) |m| {
                if (std.mem.findScalar(usize, removed, m.remote_id.?) != null) continue;
                const found = try previous.getOrPut(tmp, m.raw);
                if (!found.found_existing) found.value_ptr.* = .empty;
                try found.value_ptr.append(tmp, m.remote_id.?);
            }
        }
        for (view.messages) |*m| {
            if (previous.getPtr(m.raw)) |ids| m.remote_id = ids.pop();
            if (m.remote_id == null) {
                m.remote_id = view.next;
                view.next += 1;
            }
            try tree.message(box, m.remote_id.?, m);
        }
        view.image = .{ .allocator = s.a, .name = "upas/fs", .debug = s.debug, .disk = .memory(s.io, ""), .entries = tree.entries.items };
        return view;
    }
    fn unchanged(a: Io.File.Stat, b: Io.File.Stat) bool {
        return a.inode == b.inode and a.size == b.size and std.meta.eql(a.mtime, b.mtime) and std.meta.eql(a.ctime, b.ctime);
    }

    fn watch(s: *Store, initial: *Snapshot, address: Str) Io.Cancelable!void {
        var prior = initial;
        s.mutex.lockUncancelable(s.io);
        defer {
            prior.release(s.a);
            s.mutex.unlock(s.io);
        }
        while (!s.stopping.load(.acquire)) {
            if (prior == s.current.?) {
                s.changed.waitTimeout(s.io, &s.mutex, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(15) } }) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => {
                        const now = Io.Dir.cwd().statFile(s.io, s.path, .{}) catch |cause| if (cause == error.Canceled) return error.Canceled else continue;
                        if (s.stamp) |seen| if (unchanged(now, seen)) continue;
                        s.refresh() catch |cause| if (cause == error.Canceled) return error.Canceled else continue;
                    },
                };
                continue;
            }
            // Retain both views while notifying. A slow or missing local
            // plumber must not block mailbox readers and control writes.
            const next = s.current.?;
            next.refs += 1;
            s.mutex.unlock(s.io);
            s.notify(address, prior, next) catch {};
            s.mutex.lockUncancelable(s.io);
            prior.release(s.a);
            prior = next;
        }
    }

    fn notify(s: *Store, address: Str, prior: *const Snapshot, next: *const Snapshot) !void {
        var connection: @import("client.zig").Session = undefined;
        try connection.connect(s.io, address, s.user, "", false);
        defer connection.close(s.io);
        connection.client.quiet = true;
        try connection.client.walk("send");
        try connection.client.open(1);
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        var ids = std.AutoHashMapUnmanaged(usize, void).empty;
        for (next.messages) |m| try ids.put(a, m.remote_id.?, {});
        var bytes = Io.Writer.Allocating.init(a);
        var offset: u64 = 0;
        for ([_][]const mailbox.Message{ prior.messages, next.messages }, [_]bool{ true, false }) |messages, deleted| {
            for (messages) |*m| {
                const id = m.remote_id.?;
                if (if (deleted) ids.contains(id) else id < prior.next) continue;
                bytes.clearRetainingCapacity();
                try notice(&bytes.writer, s.mount, m, deleted);
                try connection.client.write(offset, bytes.written());
                offset += bytes.written().len;
            }
        }
    }
    fn refresh(s: *Store) !void {
        const before = try Io.Dir.cwd().statFile(s.io, s.path, .{});
        const bytes = try Io.Dir.cwd().readFileAlloc(s.io, s.path, s.a, .unlimited);
        defer s.a.free(bytes);
        const after = try Io.Dir.cwd().statFile(s.io, s.path, .{});
        if (!unchanged(before, after)) return error.MailboxChanged;
        errdefer s.stamp = null;
        s.stamp = after;
        if (s.current) |old| if (std.mem.eql(u8, old.bytes, bytes)) return;
        s.publish(try s.build(bytes, &.{}));
    }
    fn write(s: *Store, path: Str, expected: ?Str, content: Str) !void {
        const io = s.io;
        const cwd = Io.Dir.cwd();
        const info: ?Io.File.Stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (expected == null) null else return error.MailboxChanged,
            else => return err,
        };
        if (info) |stat| if (stat.kind != .file or stat.nlink != 1) return error.InvalidMailbox;
        const lock = if (info != null) try cwd.openFile(io, path, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
        }) else null;
        defer if (lock) |f| f.close(io);
        const permissions: Io.File.Permissions = if (info) |stat| stat.permissions else if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
        var tmp = try cwd.createFileAtomic(io, path, .{ .replace = info != null, .permissions = permissions });
        defer tmp.deinit(io);
        if (lock) |file| {
            const before = info.?;
            if (expected) |data| if (before.size != data.len) return error.MailboxChanged;
            var buf: [8192]u8 = undefined;
            var pos: u64 = 0;
            while (pos < before.size) {
                const chunk = buf[0..@min(buf.len, before.size - pos)];
                if (try file.readPositionalAll(io, chunk, pos) != chunk.len) return error.MailboxChanged;
                if (expected) |data| {
                    if (!std.mem.eql(u8, data[@intCast(pos)..][0..chunk.len], chunk)) return error.MailboxChanged;
                } else {
                    if (pos == 0 and !std.mem.startsWith(u8, chunk, "From ")) return error.InvalidMailbox;
                    try tmp.file.writeStreamingAll(io, chunk);
                    if (pos + chunk.len == before.size and chunk[chunk.len - 1] != '\n') try tmp.file.writeStreamingAll(io, "\n");
                }
                pos += chunk.len;
            }
        }
        try tmp.file.writeStreamingAll(io, content);
        try tmp.file.sync(io);
        if (info) |before| {
            const now = try cwd.statFile(io, path, .{ .follow_symlinks = false });
            if (before.inode != now.inode or before.size != now.size or !std.meta.eql(before.mtime, now.mtime) or !std.meta.eql(before.ctime, now.ctime)) return error.MailboxChanged;
            try tmp.replace(io);
        } else try tmp.link(io);
    }
    fn control(ctx: *anyopaque, command: Str) anyerror!void {
        const s: *Store = @ptrCast(@alignCast(ctx));
        try s.mutex.lock(s.io);
        defer s.mutex.unlock(s.io);
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        var args = std.mem.tokenizeAny(u8, command, " \t\r\n");
        const op = args.next() orelse return error.BadControl;
        if (std.mem.eql(u8, op, "refresh") and args.next() == null) return s.refresh();
        const target = args.next() orelse return error.BadControl;
        const current = s.current.?;
        if (std.mem.eql(u8, op, "save")) {
            if (!@import("post9p.zig").validName(target) or target[0] == '.' or std.mem.findScalar(u8, target, ':') != null or
                std.ascii.eqlIgnoreCase(target, std.fs.path.basename(s.path))) return error.BadMailboxName;
            const id = try number(args.next() orelse return error.BadControl);
            if (args.next() != null) return error.BadControl;
            const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(s.path) orelse ".", target });
            for (current.messages) |m| if (m.remote_id == id) {
                if (m.unixheader.len == 0) return error.InvalidMailbox;
                return s.write(path, null, m.raw);
            };
            return error.MessageUnavailable;
        }
        if (!std.mem.eql(u8, op, "delete") or !std.mem.eql(u8, target, "mbox")) return error.BadControl;
        var removed: std.ArrayList(usize) = .empty;
        while (args.next()) |arg| {
            const id = try number(arg);
            if (std.mem.findScalar(usize, removed.items, id) == null) try removed.append(a, id);
        }
        if (removed.items.len == 0) return;
        var remaining = Io.Writer.Allocating.init(a);
        var count: usize = 0;
        for (current.messages) |m| {
            if (std.mem.findScalar(usize, removed.items, m.remote_id.?) != null) {
                count += 1;
            } else try remaining.writer.writeAll(m.raw);
        }
        if (count != removed.items.len) return error.MessageUnavailable;
        const view = try s.build(remaining.written(), removed.items);
        errdefer view.release(s.a);
        try s.write(s.path, current.bytes, view.bytes);
        s.publish(view);
    }
    fn number(raw: Str) !usize {
        return std.fmt.parseInt(usize, std.mem.trimEnd(u8, raw, "/"), 10) catch error.BadControl;
    }
    fn session(s: *Store, in: *Io.Reader, out: *Io.Writer) !void {
        try s.mutex.lock(s.io);
        const view = s.current.?;
        view.refs += 1;
        s.mutex.unlock(s.io);
        defer {
            s.mutex.lockUncancelable(s.io);
            view.release(s.a);
            s.mutex.unlock(s.io);
        }
        try view.image.session(in, out);
    }
};

pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var path: ?Str = null;
    var nodflt = false;
    var debug = false;
    var service: ?Str = null;
    var plumbing = true;
    var mount: Str = "/mail/fs";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..]) |flag| switch (flag) {
            'f', 'm', 'S' => {
                i += 1;
                if (i >= args.len) return error.Usage;
                if (flag == 'f') path = args[i] else if (flag == 'm') mount = args[i] else service = args[i];
            },
            's' => service = "upasfs",
            'd' => debug = true,
            'n' => nodflt = true,
            'p' => plumbing = false,
            else => return error.Usage,
        };
    }
    var t = Tree{ .a = a, .user = user };
    _ = try t.add(0, ".", null);
    if (path != null or !nodflt) {
        const file = path orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail", "mbox" });
        var store = Store{ .mount = mount, .io = io, .a = gpa, .path = file, .user = user, .debug = debug };
        try store.refresh();
        defer store.current.?.release(gpa);
        if (service) |name| {
            var worker: ?Io.Future(Io.Cancelable!void) = null;
            defer if (worker) |*task| {
                store.stopping.store(true, .release);
                task.cancel(io) catch {};
            };
            if (plumbing) {
                const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
                const address = try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns});
                const initial = store.current.?;
                initial.refs += 1;
                worker = io.concurrent(Store.watch, .{ &store, initial, address }) catch |err| {
                    initial.release(gpa);
                    return err;
                };
            }
            try @import("post9p.zig").serve(io, gpa, user, env, name, &store, Store.session);
        } else {
            var buf: [8192 + 24]u8 = undefined;
            var input = Io.File.stdin().readerStreaming(io, &buf);
            try store.session(&input.interface, out);
        }
        return 0;
    }
    const image = ram.Image{ .allocator = gpa, .name = "upas/fs", .debug = debug, .disk = .memory(io, ""), .entries = t.entries.items };
    try image.serve(user, env, service, out);
    return 0;
}

test "mailfs notifies subscribers using the configured mount name and envelope sender" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message = try mailbox.Message.parse(a, "From fixture Mon Jan 02 01:02:03 UTC 2006\nSubject: Test\n\ntext\n", 0);
    message.remote_id = 17;
    var output = Io.Writer.Allocating.init(a);
    try notice(&output.writer, "Mail/", &message, false);
    var pending: Str = output.written();
    const frame = try @import("plumb.zig").Message.unpack(a, &pending);
    try t.expectEqualStrings("Mail/mbox/17", frame.data);
    try t.expectEqualStrings("fixture", frame.lookup("sender").?);
    try t.expectEqualStrings("new", frame.lookup("mailtype").?);
}
