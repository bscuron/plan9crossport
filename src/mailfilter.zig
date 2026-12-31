// Native equivalents of the Upas profile scripts, with no temporary token files.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Command = @import("command.zig").Command;
const bayes = @import("bayes.zig");
const msgtok = @import("msgtok.zig");
const mail = @import("mail.zig");
const mailbox = @import("mailbox.zig");
fn features(a: Alloc, data: Str, now: i64) !bayes.Profile {
    const msg = try mailbox.Message.parse(a, data, 0);
    var body = Io.Writer.Allocating.init(a);
    try msg.text(&body.writer);
    var text = Io.Writer.Allocating.init(a);
    try text.writer.writeAll(msg.unixheader);
    try text.writer.writeAll(try mailbox.words(a, msg.header));
    try text.writer.writeByte('\n');
    if (std.mem.startsWith(u8, body.written(), "From ")) try text.writer.writeByte(' ');
    try text.writer.writeAll(try std.mem.replaceOwned(u8, a, body.written(), "\nFrom ", "\n From "));
    try text.writer.writeByte('\n');
    var tokens = Io.Writer.Allocating.init(a);
    try msgtok.tokenize(a, text.written(), msgtok.program_data, 20, false, &tokens.writer);
    var it = std.mem.tokenizeScalar(u8, tokens.written(), '\n');
    var p = bayes.Profile{};
    while (it.next()) |token| try p.increment(a, token, 1, now);
    return p;
}
fn children(io: Io, a: Alloc, env: *const Env, path: Str) ![]usize {
    var ids: std.ArrayList(usize) = .empty;
    if (Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| try ids.append(a, std.fmt.parseInt(usize, e.name, 10) catch continue);
    } else |err| {
        if (err != error.FileNotFound or std.fs.path.isAbsolute(path)) return err;
        var listing = Io.Writer.Allocating.init(a);
        const status = try @import("client.zig").run(io, a, env.get("USER") orelse env.get("USERNAME") orelse "none", env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "ls", "--", try a.dupeSentinel(u8, path, 0) }, &listing.writer);
        if (status != 0) return error.MailboxUnavailable;
        var lines = std.mem.tokenizeScalar(u8, listing.written(), '\n');
        while (lines.next()) |key| try ids.append(a, std.fmt.parseInt(usize, key, 10) catch continue);
    }
    std.mem.sort(usize, ids.items, {}, std.sort.asc(usize));
    return ids.items;
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, cmd: Command, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len == 0) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return error.NoHome;
    const path = args[0];
    const multiple = cmd == .spambox or cmd == .unspambox;
    const ids: []const usize = if (multiple) try children(io, a, env, path) else &.{0};
    if (ids.len == 0) {
        try out.print("no messages in {s}\n", .{path});
        return 1;
    }
    var profiles = [_]bayes.Profile{ .{}, .{} };
    for (&profiles, [_]Str{ "_prof.mbox", "_prof.spam" }) |*p, name| {
        const file = try std.fs.path.join(a, &.{ home, "mail", name });
        try p.load(io, a, file, 1, now);
    }
    if (multiple) try out.writeAll("adding");
    for (ids) |id| {
        var msg_arena = std.heap.ArenaAllocator.init(gpa);
        defer msg_arena.deinit();
        const m = msg_arena.allocator();
        const source = if (multiple) try std.fmt.allocPrint(m, "{s}/{d}", .{ path, id }) else path;
        const p = try features(m, try mail.load(io, m, env, source), now);
        if (cmd == .isspam) {
            var score = bayes.Score{};
            try score.classify(&profiles, &p, 15);
            try out.print("{s} {d:.6}\n", .{ profiles[score.best].name, score.prob });
            for (score.words[0..score.len]) |w| try out.print("  {s} {d:.6}\n", .{ w.key, w.prob[score.best] });
            if (score.best == 1) {
                try out.writeAll("spam\n");
                return 0;
            }
            try out.writeAll("ok\n");
            return 1;
        }
        if (multiple) try out.print("  {d}", .{id});
        for (p.table.keys(), p.table.values()) |key, value| {
            const k = try a.dupe(u8, key);
            const change = if (cmd == .spam or cmd == .spambox) value.count else -value.count;
            try profiles[0].increment(a, k, -change, now);
            try profiles[1].increment(a, k, change, now);
        }
    }
    for (&profiles) |*p| try p.save(io, a, p.name, now);
    return 0;
}

fn destination(a: Alloc, m: *const mailbox.Message, args: []const [:0]const u8, header: bool, body: bool) !Str {
    var fields = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
    _ = fields.next();
    const from = fields.next() orelse m.field("from");
    const sender = if (std.mem.cutScalar(u8, from, '!')) |v| v[1] else from;
    const text = m.raw[m.unixheader.len..];
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        var re = @import("regexp.zig").compile(a, args[i], .{}) catch continue;
        defer re.deinit();
        for ([_]Str{ sender, text }, 0..) |target, j| {
            if (j != 0 and !header) break;
            const match = try re.find(target, 0) orelse continue;
            if (j != 0 and !body and match.groups[0].?.start >= m.header.len) continue;
            var path = Io.Writer.Allocating.init(a);
            try match.substitute(target, args[i + 1], &path.writer);
            return path.written();
        }
    }
    return args[1];
}
pub fn filter(io: Io, gpa: Alloc, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var header = false;
    var body = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        for (args[0][1..]) |flag| switch (flag) {
            'b' => {
                body = true;
                header = true;
            },
            'h' => header = true,
            else => return error.Usage,
        };
    }
    if (args.len < 2 or args.len % 2 != 0) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    const bytes = try r.interface.allocRemaining(a, .unlimited);
    const message = try mailbox.Message.parse(a, bytes, 0);
    const path = try destination(a, &message, args, header, body);
    var data = Io.Writer.Allocating.init(a);
    if (message.unixheader.len > 0) try data.writer.writeAll(message.unixheader) else {
        const from = std.mem.sliceTo(message.field("from"), ' ');
        try data.writer.print("From {s} ", .{if (from.len > 0) from else "unknown"});
        try @import("calendar.zig").writeDate(io, null, Io.Timestamp.now(io, .real).toSeconds(), &data.writer);
    }
    const raw = message.raw[message.unixheader.len..];
    try data.writer.writeAll(try std.mem.replaceOwned(u8, a, raw, "\nFrom ", "\n From "));
    if (!std.mem.endsWith(u8, raw, "\n")) try data.writer.writeByte('\n');
    try data.writer.writeByte('\n');
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer f.close(io);
    try io.vtable.fileSeekTo(io.userdata, f, try f.length(io));
    try f.writeStreamingAll(io, data.written());
    return 0;
}
test "sender and header matches precede body rules in the delivery filter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mailbox.Message.parse(a, "From host!user Fri\nSubject: news\n\nsales\n", 0);
    const rules = &.{ "rcvr", "default", "sales", "junk", "news", "newsletter", "^user$", "saved-&" };
    try std.testing.expectEqualStrings("saved-user", try destination(a, &m, rules, false, false));
    try std.testing.expectEqualStrings("newsletter", try destination(a, &m, rules, true, false));
    try std.testing.expectEqualStrings("junk", try destination(a, &m, rules, true, true));
}
