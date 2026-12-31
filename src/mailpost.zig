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

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, reply: ?Str, draft: Str) !void {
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
