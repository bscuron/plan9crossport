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
        const from = try mailbox.addresses(a, m.field("from"), " ");
        const author = try mailbox.addresses(a, m.field("sender"), " ");
        const reply = try mailbox.addresses(a, m.field("reply-to"), " ");
        const values = [_]struct { Str, Str }{
            .{ "from", if (from.len > 0) from else sender },
            .{ "to", try mailbox.addresses(a, m.field("to"), " ") },
            .{ "cc", try mailbox.addresses(a, m.field("cc"), " ") },
            .{ "replyto", if (reply.len != 0) reply else if (from.len != 0) from else if (author.len != 0) author else sender },
            .{ "unixdate", date },
            .{ "subject", m.field("subject") },
            .{ "type", m.mime },
            .{ "disposition", if (eq(disposition, "attachment")) "file" else if (eq(disposition, "inline")) "inline" else "" },
            .{ "filename", m.filename },
            .{ "digest", try std.fmt.allocPrint(a, "{x}", .{digest}) },
            .{ "bcc", try mailbox.addresses(a, m.field("bcc"), " ") },
            .{ "inreplyto", m.field("in-reply-to") },
            .{ "date", if (m.field("date").len != 0) m.field("date") else date },
            .{ "sender", author },
            .{ "messageid", m.field("message-id") },
            .{ "lines", try std.fmt.allocPrint(a, "{d}", .{std.mem.count(u8, m.rawbody, "\n")}) },
        };
        var info = Io.Writer.Allocating.init(a);
        for (values) |kv| {
            _ = try t.add(dir, kv[0], if (eq(kv[0], "subject")) m.raw_subject else kv[1]);
            try info.writer.print("{s}\n", .{kv[1]});
        }
        _ = try t.add(dir, "info", info.written());
        _ = try t.add(dir, "rawunix", m.raw);
        _ = try t.add(dir, "raw", m.raw[m.unixheader.len..]);
        _ = try t.add(dir, "unixheader", m.unixheader);
        const header = if (m.mime_part) "" else m.header;
        _ = try t.add(dir, "rawheader", header);
        _ = try t.add(dir, "mimeheader", if (m.mime_part) m.header else "");
        _ = try t.add(dir, "header", try mailbox.words(a, header));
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

fn envelopeAddress(a: Alloc, m: *const mailbox.Message) !struct { sender: Str, date: Str } {
    var words = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
    _ = words.next();
    const fallback = words.next() orelse "";
    const from = try mailbox.addresses(a, m.field("from"), " ");
    return .{ .sender = if (from.len > 0) from else fallback, .date = std.mem.trim(u8, words.rest(), " \t\r\n") };
}

const Biff = struct {
    out: *Io.Writer,
    mutex: Io.Mutex = .init,
    fn emit(b: *Biff, io: Io, a: Alloc, m: *const mailbox.Message) !void {
        const meta = try envelopeAddress(a, m);
        try b.mutex.lock(io);
        defer b.mutex.unlock(io);
        try b.out.print("[ {s} / {s} / {d} ]\n", .{ meta.sender, m.raw_subject, m.raw.len });
        try b.out.flush();
    }
};

fn notice(a: Alloc, out: *Io.Writer, mount: Str, name: Str, m: *const mailbox.Message, deleted: bool) !void {
    const plumb = @import("plumb.zig");
    const meta = try envelopeAddress(a, m);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(m.raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var length: [32]u8 = undefined;
    var attrs = [_]plumb.Attribute{
        .{ .name = "filetype", .value = "mail" },
        .{ .name = "sender", .value = meta.sender },
        .{ .name = "length", .value = try std.fmt.bufPrint(&length, "{d}", .{m.raw.len}) },
        .{ .name = "mailtype", .value = if (deleted) "delete" else "new" },
        .{ .name = "date", .value = meta.date },
        .{ .name = "digest", .value = &hex },
    };
    var path: [std.fs.max_path_bytes + 48]u8 = undefined;
    const event = plumb.Message{ .src = "mailfs", .dst = "seemail", .wdir = "/mail/fs", .attrs = .fromOwnedSlice(&attrs), .data = try std.fmt.bufPrint(&path, "{s}/{s}/{d}", .{ std.mem.trimEnd(u8, mount, "/"), name, m.remote_id.? }) };
    try event.pack(out);
}

const Fields = mailbox.Fields;

// upas/fs -l uses lib9's existing #9/log/fs file, or a diagnostic
// stream when unavailable. Never create a system log from a 9P write.
const Log = struct {
    path: ?Str = null,
    host: Str,
    mutex: Io.Mutex = .init,

    fn append(log: *Log, io: Io, bytes: Str) !void {
        const path = log.path orelse return error.NoLog;
        const cwd = Io.Dir.cwd();
        const stat = try cwd.statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1) return error.NoLog;
        const file = try cwd.openFile(io, path, .{ .mode = .write_only, .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true });
        defer file.close(io);
        const now = try file.stat(io);
        if (now.inode != stat.inode or now.nlink != 1 or now.kind != .file) return error.NoLog;
        try file.writePositionalAll(io, bytes, now.size);
    }

    fn report(log: *Log, s: *Store, view: *Snapshot, removed: ?[]const usize) void {
        if (log.path) |path| if (std.mem.eql(u8, path, s.path)) return;
        const calendar = @import("calendar.zig");
        const now = calendar.Civil.localTime(s.io, null, Io.Timestamp.now(s.io, .real).toSeconds());
        const pid = switch (@import("builtin").os.tag) {
            .windows => std.os.windows.GetCurrentProcessId(),
            .linux => std.os.linux.getpid(),
            else => std.c.getpid(),
        };
        var line: [256]u8 = undefined;
        const prefix = std.fmt.bufPrint(&line, "{s} {s} {d:>2} {d:0>2}:{d:0>2}:{d:0>2} {s}.{d}: ", .{ log.host, calendar.months[now.month - 1][0..3], now.day, now.time.getHoursIntoDay(), now.time.getMinutesIntoHour(), now.time.getSecondsIntoMinute(), s.user, pid }) catch return;
        var batch = Io.Writer.Allocating.init(s.a);
        defer batch.deinit();
        const out = &batch.writer;
        if (removed == null) {
            out.print("{s}reading '{s}'\n", .{ prefix, s.path }) catch return;
        }
        if (removed) |ids| {
            for (s.current.?.messages) |*m| {
                if (std.mem.findScalar(usize, ids, m.remote_id.?) != null) message(s, out, prefix, "deleting", m) catch return;
            }
            out.print("{s}writing new mbox\n", .{prefix}) catch return;
        }
        for (view.messages) |*m| {
            const action: Str = if (removed != null) "writing" else if (s.current != null and m.remote_id.? < s.current.?.next) "duplicate" else "new";
            message(s, out, prefix, action, m) catch return;
        }
        out.print("{s}{s}\n", .{ prefix, if (removed != null) @as(Str, "wrote new mbox") else "mbox read" }) catch return;
        log.mutex.lock(s.io) catch return;
        defer log.mutex.unlock(s.io);
        log.append(s.io, batch.written()) catch std.debug.print("{s}", .{batch.written()});
    }

    fn message(s: *Store, out: *Io.Writer, prefix: Str, action: Str, m: *const mailbox.Message) !void {
        const from = try mailbox.addresses(s.a, m.field("from"), " ");
        defer s.a.free(from);
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(m.raw, &digest, .{});
        try out.print("{s}{s} msg from {s} digest {x}\n", .{ prefix, action, if (from.len == 0) @as(Str, "?") else from, digest });
    }
};

/// Commit a local mailbox edit only if the locked original still matches.
pub fn replaceMailbox(io: Io, path: Str, expected: Str, kept: Str) !void {
    try Store.write(io, path, .{ .replace = expected }, kept);
}

/// Local equivalent of the mailbox ctl "save" request.
pub fn saveMessage(io: Io, a: Alloc, source: Str, target: Str, m: *const mailbox.Message) !void {
    if (!Registry.valid(target) or std.ascii.eqlIgnoreCase(target, std.fs.path.basename(source))) return error.BadMailboxName;
    if (m.unixheader.len == 0) return error.InvalidMailbox;
    const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(source) orelse ".", target });
    defer a.free(path);
    try Store.write(io, path, .save, m.raw);
}

const Store = struct {
    io: Io,
    a: Alloc,
    path: Str,
    user: Str,
    debug: bool,
    logger: ?*Log = null,
    mutex: Io.Mutex = .init,
    current: ?*Snapshot = null,
    stamp: ?Io.File.Stat = null,
    mount: Str = "/mail/fs",
    changed: Io.Condition = .init,
    stopping: std.atomic.Value(bool) = .init(false),

    name: Str,
    refs: usize = 1,
    worker: ?Io.Future(Io.Cancelable!void) = null,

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
        const box = try tree.add(0, s.name, null);
        {
            const ctl = try tree.add(box, "ctl", "");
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

    fn watch(s: *Store, initial: *Snapshot, address: ?Str, biff: ?*Biff) Io.Cancelable!void {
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
            s.notify(address, biff, prior, next) catch {};
            s.mutex.lockUncancelable(s.io);
            prior.release(s.a);
            prior = next;
        }
    }

    fn notify(s: *Store, address: ?Str, biff: ?*Biff, prior: *const Snapshot, next: *const Snapshot) !void {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        if (biff) |b| {
            for (next.messages) |*m| {
                if (m.remote_id.? >= prior.next) b.emit(s.io, a, m) catch |err| if (err == error.Canceled) return error.Canceled;
            }
        }
        var connection: @import("client.zig").Session = undefined;
        try connection.connect(s.io, address orelse return, s.user, "", false);
        defer connection.close(s.io);
        connection.client.quiet = true;
        try connection.client.walk("send");
        try connection.client.open(1);
        var ids = std.AutoHashMapUnmanaged(usize, void).empty;
        for (next.messages) |m| try ids.put(a, m.remote_id.?, {});
        var bytes = Io.Writer.Allocating.init(a);
        var offset: u64 = 0;
        for ([_][]const mailbox.Message{ prior.messages, next.messages }, [_]bool{ true, false }) |messages, deleted| {
            for (messages) |*m| {
                const id = m.remote_id.?;
                if (if (deleted) ids.contains(id) else id < prior.next) continue;
                bytes.clearRetainingCapacity();
                try notice(a, &bytes.writer, s.mount, s.name, m, deleted);
                try connection.client.write(offset, bytes.written());
                offset += bytes.written().len;
            }
        }
    }
    fn refresh(s: *Store) !void {
        const before = try Io.Dir.cwd().statFile(s.io, s.path, .{ .follow_symlinks = false });
        if (before.kind != .file or before.nlink != 1) return error.InvalidMailbox;
        const file = try Io.Dir.cwd().openFile(s.io, s.path, .{ .follow_symlinks = false });
        defer file.close(s.io);
        if (!unchanged(before, try file.stat(s.io))) return error.MailboxChanged;
        var reader = file.reader(s.io, &.{});
        const bytes = try reader.interface.allocRemaining(s.a, .unlimited);
        defer s.a.free(bytes);
        const after = try Io.Dir.cwd().statFile(s.io, s.path, .{ .follow_symlinks = false });
        if (!unchanged(before, after)) return error.MailboxChanged;
        if (bytes.len != 0 and !std.mem.startsWith(u8, bytes, "From ")) return error.InvalidMailbox;
        errdefer s.stamp = null;
        s.stamp = after;
        if (s.current) |old| if (std.mem.eql(u8, old.bytes, bytes)) return;
        const view = try s.build(bytes, &.{});
        if (s.logger) |logger| logger.report(s, view, null);
        s.publish(view);
    }
    const Update = union(enum) { replace: Str, save, write };
    fn write(io: Io, path: Str, update: Update, content: Str) !void {
        const expected = if (update == .replace) update.replace else null;
        const cwd = Io.Dir.cwd();
        const info: ?Io.File.Stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (update == .save) null else return error.MailboxChanged,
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
                    if (update == .save and pos + chunk.len == before.size and chunk[chunk.len - 1] != '\n') try tmp.file.writeStreamingAll(io, "\n");
                }
                pos += chunk.len;
            }
        }
        try tmp.file.writeStreamingAll(io, content);
        if (update == .write) try tmp.file.writeStreamingAll(io, "\n");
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
        if (s.stopping.load(.acquire)) return error.MailboxClosed;
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        var args = Fields{ .rest = try a.dupe(u8, command) };
        const op = args.next() orelse return error.BadControl;
        if (std.mem.eql(u8, op, "refresh") and args.next() == null) return s.refresh();
        const target = args.next() orelse return error.BadControl;
        const current = s.current.?;
        if (std.mem.eql(u8, op, "save") or std.mem.eql(u8, op, "write")) {
            if (!Registry.valid(target) or
                std.ascii.eqlIgnoreCase(target, std.fs.path.basename(s.path))) return error.BadMailboxName;
            const id = try number(args.next() orelse return error.BadControl);
            if (args.next() != null) return error.BadControl;
            const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(s.path) orelse ".", target });
            for (current.messages) |m| if (m.remote_id == id) {
                if (m.unixheader.len == 0) return error.InvalidMailbox;
                return write(s.io, path, if (op[0] == 's') .save else .write, m.raw);
            };
            return error.MessageUnavailable;
        }
        if (!std.mem.eql(u8, op, "delete") or !std.mem.eql(u8, target, s.name)) return error.BadControl;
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
        try write(s.io, s.path, .{ .replace = current.bytes }, view.bytes);
        if (s.logger) |logger| logger.report(s, view, removed.items);
        s.publish(view);
    }
    fn number(raw: Str) !usize {
        return std.fmt.parseInt(usize, std.mem.trimEnd(u8, raw, "/"), 10) catch error.BadControl;
    }
    fn close(s: *Store) void {
        s.mutex.lockUncancelable(s.io);
        s.stopping.store(true, .release);
        s.mutex.unlock(s.io);
        if (s.worker) |*task| task.cancel(s.io) catch {};
        s.release();
    }

    fn release(s: *Store) void {
        s.refs -= 1;
        if (s.refs != 0) return;
        if (s.current) |view| view.release(s.a);
        s.a.free(s.name);
        s.a.free(s.path);
        s.a.destroy(s);
    }
};

// The service holds one reference to each named store. Each 9P session
// also retains the stores and immutable trees visible at attach, so close
// cannot invalidate readers or retarget a stale control handle.
const Registry = struct {
    io: Io,
    a: Alloc,
    user: Str,
    dir: Str,
    mount: Str,
    debug: bool,
    plumber: ?Str = null,
    biff: ?*Biff = null,
    logger: ?*Log = null,
    mutex: Io.Mutex = .init,
    stores: std.ArrayList(*Store) = .empty,

    fn deinit(r: *Registry) void {
        for (r.stores.items) |s| s.close();
        r.stores.deinit(r.a);
    }

    fn add(r: *Registry, path: Str, name: Str) !void {
        for (r.stores.items) |s| {
            if (std.mem.eql(u8, s.name, name)) return error.MailboxNameInUse;
            if (std.mem.eql(u8, s.path, path)) return error.MailboxInUse;
        }
        try r.stores.ensureUnusedCapacity(r.a, 1);
        const store = try r.a.create(Store);
        {
            errdefer r.a.destroy(store);
            const owned = try r.a.dupe(u8, path);
            errdefer r.a.free(owned);
            store.* = .{ .logger = r.logger, .mount = r.mount, .io = r.io, .a = r.a, .path = owned, .user = r.user, .debug = r.debug, .name = try r.a.dupe(u8, name) };
        }
        errdefer store.close();
        try store.refresh();
        if (r.plumber != null or r.biff != null) {
            const initial = store.current.?;
            initial.refs += 1;
            store.worker = r.io.concurrent(Store.watch, .{ store, initial, r.plumber, r.biff }) catch |err| {
                initial.release(r.a);
                return err;
            };
        }
        r.stores.appendAssumeCapacity(store);
    }

    const Lease = struct { store: *Store, view: *Snapshot };
    const Connection = struct { registry: *Registry, leases: []const Lease };

    fn valid(name: Str) bool {
        return @import("post9p.zig").validName(name) and name[0] != '.' and std.mem.findAny(u8, name, ":!\r\n") == null;
    }

    fn control(ctx: *anyopaque, command: Str) anyerror!void {
        const conn: *Connection = @ptrCast(@alignCast(ctx));
        const r = conn.registry;
        const copy = try r.a.dupe(u8, command);
        defer r.a.free(copy);
        var args = Fields{ .rest = copy };
        const op = args.next() orelse return error.BadControl;
        const target = args.next() orelse return error.BadControl;
        try r.mutex.lock(r.io);
        defer r.mutex.unlock(r.io);
        if (std.mem.eql(u8, op, "open")) {
            const base = std.fs.path.basename(target);
            const name = args.next() orelse base;
            if (!valid(base) or !valid(name) or eq(name, "ctl") or args.next() != null) return error.BadMailboxName;
            const file = try std.fs.path.join(r.a, &.{ r.dir, base });
            defer r.a.free(file);
            if (!std.mem.eql(u8, target, base) and !std.mem.eql(u8, target, file)) return error.BadMailboxName;
            return r.add(file, name);
        }
        for (r.stores.items, 0..) |s, i| {
            if (!std.mem.eql(u8, s.name, target)) continue;
            for (conn.leases) |lease| {
                if (lease.store != s) continue;
                if (std.mem.eql(u8, op, "close")) {
                    _ = r.stores.orderedRemove(i);
                    s.close();
                    return;
                }
                if (std.mem.eql(u8, op, "delete")) return Store.control(s, command);
                return error.BadControl;
            }
            return error.MailboxChanged;
        }
        if (!std.mem.eql(u8, op, "close")) return error.BadControl;
    }

    fn session(r: *Registry, in: *Io.Reader, out: *Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(r.a);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = Tree{ .a = a, .user = r.user };
        _ = try tree.add(0, ".", null);
        const ctl = try tree.add(0, "ctl", "");
        var leases: std.ArrayList(Lease) = .empty;
        defer {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            for (leases.items) |lease| {
                lease.store.mutex.lockUncancelable(r.io);
                lease.view.release(r.a);
                lease.store.mutex.unlock(r.io);
                lease.store.release();
            }
        }
        {
            try r.mutex.lock(r.io);
            defer r.mutex.unlock(r.io);
            try leases.ensureTotalCapacity(a, r.stores.items.len);
            for (r.stores.items) |s| {
                try s.mutex.lock(r.io);
                defer s.mutex.unlock(r.io);
                const view = s.current.?;
                view.refs += 1;
                s.refs += 1;
                leases.appendAssumeCapacity(.{ .store = s, .view = view });
            }
        }
        var conn = Connection{ .registry = r, .leases = leases.items };
        tree.entries.items[ctl].stat.mode = 0o600;
        tree.entries.items[ctl].writer = .{ .context = &conn, .write = control };
        for (leases.items) |lease| {
            const offset = tree.entries.items.len - 1;
            const entries = lease.view.image.entries[1..];
            try tree.entries.ensureUnusedCapacity(a, entries.len);
            for (entries) |entry| {
                var e = entry;
                if (e.parent != 0) e.parent += offset;
                e.stat.qid.path += offset;
                tree.entries.appendAssumeCapacity(e);
            }
        }
        const image = ram.Image{ .allocator = r.a, .name = "upas/fs", .debug = r.debug, .disk = .memory(r.io, ""), .entries = tree.entries.items };
        try image.session(in, out);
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
    var biffing = false;
    var logging = false;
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
            'l' => logging = true,
            'b' => biffing = true,
            's' => service = "upasfs",
            'd' => debug = true,
            'n' => nodflt = true,
            'p' => plumbing = false,
            else => return error.Usage,
        };
    }
    const path_arg = path orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail", "mbox" });
    var cwd: [Io.Dir.max_path_bytes]u8 = undefined;
    const file = try std.fs.path.resolve(a, &.{ cwd[0..try std.process.currentPath(io, &cwd)], path_arg });
    var registry = Registry{ .io = io, .a = gpa, .user = user, .debug = debug, .mount = mount, .dir = std.fs.path.dirname(file) orelse return error.InvalidMailbox };
    // A stdio server reserves stdout for 9P replies.
    var errout: Io.File.Writer = .initStreaming(.stderr(), io, &.{});
    var biff = Biff{ .out = if (service == null) &errout.interface else out };
    if (biffing) registry.biff = &biff;
    var log = Log{ .host = env.get("sysname") orelse env.get("HOSTNAME") orelse env.get("COMPUTERNAME") orelse "gnot" };
    if (logging) {
        if (env.get("PLAN9")) |root| if (std.fs.path.isAbsolute(root)) {
            log.path = try std.fs.path.join(a, &.{ root, "log", "fs" });
        };
        registry.logger = &log;
    }
    defer registry.deinit();
    if (service != null and plumbing) {
        const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
        registry.plumber = try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns});
    }
    if (path != null or !nodflt) try registry.add(file, "mbox");
    if (service) |name| {
        try @import("post9p.zig").serve(io, gpa, user, env, name, &registry, Registry.session);
    } else {
        var buf: [8192 + 24]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        try registry.session(&input.interface, out);
    }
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
    try notice(a, &output.writer, "Mail/", "mbox", &message, false);
    var pending: Str = output.written();
    const frame = try @import("plumb.zig").Message.unpack(a, &pending);
    try t.expectEqualStrings("Mail/mbox/17", frame.data);
    try t.expectEqualStrings("fixture", frame.lookup("sender").?);
    try t.expectEqualStrings("new", frame.lookup("mailtype").?);
}
