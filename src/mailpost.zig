// Translate an Acme Mail draft into marshal -8 arguments and stdin.
// A helper is only run when explicitly configured. No shell interprets
// addresses, attachment names or any text from the draft.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Args = std.ArrayList(Str);
const eq = std.ascii.eqlIgnoreCase;

const Request = struct {
    argv: []const Str,
    input: Str,

    fn list(req: Request, out: *Io.Writer, prefix: Str) !void {
        var i: usize = 2;
        while (i + 1 < req.argv.len) : (i += 2) {
            const op = req.argv[i];
            if (std.mem.eql(u8, op, "-R")) continue;
            try out.print("{s}{s}: {s}\n", .{ prefix, if (std.mem.eql(u8, op, "-A")) @as(Str, "Include") else "Attach", req.argv[i + 1] });
        }
    }
    fn archiveEntry(req: Request, out: *Io.Writer, user: Str, date: Str) !void {
        if (std.mem.findAny(u8, user, "\r\n") != null) return error.InvalidHeader;
        try out.print("From {s} {s}From: {s}\nDate: {s}", .{ user, date, user, date });
        try req.list(out, "");
        try out.writeAll("Content-Type: text/plain; charset=\"UTF-8\"\nContent-Transfer-Encoding: 8bit\n");
        var rest = req.input;
        while (rest.len != 0) {
            const n = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
            if (std.ascii.startsWithIgnoreCase(rest, "from")) try out.writeByte(' ');
            try out.writeAll(rest[0..n]);
            rest = rest[n..];
        }
        try req.list(out, "=====> ");
        try out.writeByte('\n');
    }
    pub fn archive(req: Request, io: Io, a: Alloc, env: *const std.process.Environ.Map, user: Str, path: Str) !void {
        var date = Io.Writer.Allocating.init(a);
        try @import("calendar.zig").writeDate(io, env.get("timezone"), Io.Timestamp.now(io, .real).toSeconds(), &date.writer);
        var entry = Io.Writer.Allocating.init(a);
        try req.archiveEntry(&entry.writer, user, date.written());
        const cwd = Io.Dir.cwd();
        const before = try cwd.statFile(io, path, .{ .follow_symlinks = false });
        if (before.kind != .file or before.nlink != 1) return error.InvalidArchive;
        const file = try cwd.openFile(io, path, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.nlink != 1 or before.inode != stat.inode) return error.InvalidArchive;
        try file.writePositionalAll(io, entry.written(), stat.size);
        try file.sync(io);
    }
};

fn prepare(a: Alloc, program: Str, reply: ?Str, draft: Str) !Request {
    var argv: Args = .empty;
    try argv.appendSlice(a, &.{ program, "-8" });
    if (reply) |file| try argv.appendSlice(a, &.{ "-R", file });
    var recipients = [_]Args{ .empty, .empty, .empty };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var headers = Io.Writer.Allocating.init(a);
    var first = true;
    var rest = draft;
    while (true) {
        const pair = std.mem.cutScalar(u8, rest, '\n') orelse return error.IncompleteHeaders;
        rest = pair[1];
        const line = std.mem.trimEnd(u8, pair[0], "\r");
        if (std.mem.findAny(u8, line, "\x00\r") != null) return error.InvalidHeader;
        var words = std.mem.tokenizeAny(u8, line, ", \t");
        const key = words.next() orelse break;
        defer first = false;
        if (eq(key, "Attach:") or eq(key, "Include:")) {
            const flag: Str = if (eq(key, "Attach:")) "-a" else "-A";
            while (words.next()) |path| try argv.appendSlice(a, &.{ flag, path });
            continue;
        }
        const index: usize = if (eq(key, "To:") or eq(key, "From:")) 0 else if (eq(key, "CC:")) 1 else if (eq(key, "BCC:")) 2 else if (first) blk: {
            words.reset();
            break :blk 0;
        } else {
            try headers.writer.print("{s}\n", .{line});
            continue;
        };
        while (words.next()) |address| {
            if ((try seen.getOrPut(a, address)).found_existing) continue;
            try recipients[index].append(a, address);
        }
    }
    if (seen.count() == 0) return error.NoRecipients;
    var message = Io.Writer.Allocating.init(a);
    for (recipients, [_]Str{ "To", "CC", "BCC" }) |items, label| {
        if (items.items.len == 0) continue;
        try message.writer.print("{s}: {s}\n", .{ label, try std.mem.join(a, ", ", items.items) });
    }
    try message.writer.writeAll(headers.written());
    try message.writer.writeByte('\n');
    try message.writer.writeAll(rest);
    if (rest.len != 0 and !std.mem.endsWith(u8, rest, "\n")) try message.writer.writeByte('\n');
    if (!std.mem.endsWith(u8, message.written(), "\n\n")) try message.writer.writeByte('\n');
    return .{ .argv = argv.items, .input = message.written() };
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, reply: ?Str, draft: Str) !Request {
    const program = env.get("PLAN9_MAIL_MARSHAL") orelse return error.DeliveryUnavailable;
    if (!std.fs.path.isAbsolute(program)) return error.DeliveryUnavailable;
    const request = try prepare(a, program, reply, draft);
    var child = try std.process.spawn(io, .{
        .argv = request.argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer child.kill(io);
    {
        const input = child.stdin.?;
        child.stdin = null;
        defer input.close(io);
        try input.writeStreamingAll(io, request.input);
    }
    if (!(try child.wait(io)).success()) return error.MarshalFailed;
    return request;
}

test "Mail prepares a reply with inline original and a blank line at EOF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try prepare(arena.allocator(), "/fixture", "Mail/mbox/2/", "To: joe@example.invalid\nSubject: Re: Demo 2\nInclude: Mail/mbox/2/raw\n\nhello offline");
    try std.testing.expectEqualStrings("/fixture -8 -R Mail/mbox/2/ -A Mail/mbox/2/raw", try std.mem.join(arena.allocator(), " ", r.argv));
    try std.testing.expectEqualStrings("To: joe@example.invalid\nSubject: Re: Demo 2\n\nhello offline\n\n", r.input);
}

test "Mail accepts a recipient line and deduplicates copies without interpreting shell syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try prepare(a, "/fixture", null, "one, two\ncC: two three\nBCC: four,one\nAttach: x;y\n\nbody\n");
    try std.testing.expectEqualStrings("x;y", r.argv[3]);
    try std.testing.expectEqualStrings("To: one, two\nCC: three\nBCC: four\n\nbody\n\n", r.input);
    try std.testing.expectError(error.NoRecipients, prepare(a, "/fixture", null, "\n"));
    try std.testing.expectError(error.IncompleteHeaders, prepare(a, "/fixture", null, "To: incomplete"));
}

test "Mail outgoing copy quotes envelope-like lines and lists attachments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try prepare(a, "/fixture", null, "To: joe@example.invalid\nAttach: demo.bin\n\nfRoM xyz\n");
    var out = Io.Writer.Allocating.init(a);
    try request.archiveEntry(&out.writer, "test", "date\n");
    try std.testing.expectEqualStrings("From test date\nFrom: test\nDate: date\nAttach: demo.bin\n" ++
        "Content-Type: text/plain; charset=\"UTF-8\"\nContent-Transfer-Encoding: 8bit\n" ++
        "To: joe@example.invalid\n\n fRoM xyz\n\n=====> Attach: demo.bin\n\n", out.written());
}
