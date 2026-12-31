// Read-only snapshot of an mbox exposed through the upas/fs 9P hierarchy.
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
pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var path: ?Str = null;
    var nodflt = false;
    var debug = false;
    var service: ?Str = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..]) |flag| switch (flag) {
            'f', 'S' => {
                i += 1;
                if (i >= args.len) return error.Usage;
                if (flag == 'f') path = args[i] else service = args[i];
            },
            's' => service = "upasfs",
            'd' => debug = true,
            'n' => nodflt = true,
            'p' => {},
            else => return error.Usage,
        };
    }
    var t = Tree{ .a = a, .user = user };
    _ = try t.add(0, ".", null);
    if (path != null or !nodflt) {
        const file = path orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail", "mbox" });
        const messages = try mailbox.mbox(a, try Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited));
        const dir = try t.add(0, "mbox", null);
        for (messages, 1..) |*m, n| try t.message(dir, n, m);
    }
    const image = ram.Image{ .allocator = gpa, .name = "upas/fs", .debug = debug, .disk = .memory(io, ""), .entries = t.entries.items };
    try image.serve(user, env, service, out);
    return 0;
}
