const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;

pub fn wmail(io: Io, a: Alloc, env: *const Env, args: Args) !u8 {
    const address: Str = if (args.len == 0) "" else args[0];
    const mailer = env.get("MAILER") orelse "";
    if (mailer.len == 0 or std.mem.eql(u8, mailer, "browser")) {
        const link = try std.fmt.allocPrintSentinel(a, "mailto:{s}", .{address}, 0);
        defer a.free(link);
        return @import("desktop.zig").web(io, a, env, &.{link});
    }
    var argv: std.ArrayList(Str) = .empty;
    defer argv.deinit(a);
    try argv.append(a, "9term");
    var commands = std.mem.tokenizeAny(u8, mailer, " \t\n");
    while (commands.next()) |c| try argv.append(a, c);
    try argv.append(a, address);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = env });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

// putchar(getchar()) emits 0xff at EOF. In a hex pair, that byte
// decodes to zero just like any other non-hex character.
fn escapeByte(input: *Io.Reader) !u8 {
    return input.takeByte() catch |err| switch (err) {
        error.EndOfStream => 0xff,
        else => return err,
    };
}

// The original unesc filter ignores the charset and transfer encoding
// names. Full MIME decoding is handled separately by the message reader.
fn escapes(input: *Io.Reader, out: *Io.Writer) !void {
    while (true) {
        _ = try input.streamDelimiter(out, '=');
        input.toss(1);
        const next = try escapeByte(input);
        if (next != '?') {
            try out.writeAll(&.{ '=', next });
            continue;
        }
        for (0..2) |_| _ = try input.discardDelimiterInclusive('?');
        while (true) {
            const c = try input.takeByte();
            if (c == '?') break;
            if (c == '=') {
                const high = std.fmt.charToDigit(try escapeByte(input), 16) catch 0;
                const low = std.fmt.charToDigit(try escapeByte(input), 16) catch 0;
                try out.writeByte((high << 4) | low);
            } else try out.writeByte(c);
        }
        // C consumes the byte following '?' without checking for '='.
        _ = try input.takeByte();
    }
}

fn decodeEscapes(input: *Io.Reader, out: *Io.Writer) !void {
    escapes(input, out) catch |err| if (err != error.EndOfStream) return err;
}

pub fn unesc(io: Io, _: Alloc, out: *Io.Writer) !u8 {
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    try decodeEscapes(&r.interface, out);
    return 0;
}

test "upas/unesc consumes non-overlapping pairs and retains partial hex nibbles" {
    const cases = [_]struct { Str, Str }{
        .{ "Subject: =?utf-8?Q?Caf=C3=A9_=23?= =?x?B?YQ?=\n", "Subject: Café_# YQ\n" },
        .{ "trailing=", "trailing=\xff" },
        .{ "==?x?q?=41?=.", "==?x?q?=41?=." },
        .{ "x=?unfinished", "x" },
        .{ "=?x?q?=", "\x00" },
        .{ "=?x?q?=A", "\xa0" },
        .{ "=?x?q?=gF=Fg?Xtail", "\x0f\xf0tail" },
        .{ "=?x?q?abc?", "abc" },
    };
    for (cases) |case| {
        var input = Io.Reader.fixed(case[0]);
        var buf: [128]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try decodeEscapes(&input, &w);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

const mailbox = @import("mailbox.zig");
pub fn load(io: Io, a: Alloc, env: *const Env, path: Str) !Str {
    if (std.mem.eql(u8, path, "-")) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        return r.interface.allocRemaining(a, .unlimited);
    }
    if (Io.Dir.cwd().statFile(io, path, .{})) |stat| {
        const file = if (stat.kind == .directory) try std.fs.path.join(a, &.{ path, "rawunix" }) else path;
        return Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited);
    } else |err| if (err != error.FileNotFound or std.fs.path.isAbsolute(path)) return err;
    var data = Io.Writer.Allocating.init(a);
    const remote = try std.fmt.allocPrintSentinel(a, "{s}/rawunix", .{path}, 0);
    const status = try @import("client.zig").run(io, a, env.get("USER") orelse env.get("USERNAME") orelse "none", env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "read", "--", remote }, &data.writer);
    if (status != 0) return error.FileNotFound;
    return data.written();
}
// The installed msgcat script runs sam -d on HTML and prints the initial
// line, then two views of the body. Keep this separate from the normal
// MIME text renderer, which is also used by the interactive readers.
fn htmlBody(a: Alloc, body: Str, out: *Io.Writer) !void {
    const first = std.mem.findScalar(u8, body, '\n') orelse body.len;
    try out.writeAll(body[0..@min(first + 1, body.len)]);
    var plain = Io.Writer.Allocating.init(a);
    var tags = Io.Writer.Allocating.init(a);
    var comments = Io.Writer.Allocating.init(a);
    var rest = body;
    while (std.mem.findScalar(u8, rest, '<')) |start| {
        try plain.writer.writeAll(rest[0..start]);
        rest = rest[start..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            if (std.mem.findPos(u8, rest, 4, "-->")) |end| {
                try comments.writer.writeAll(rest[0 .. end + 3]);
                rest = rest[end + 3 ..];
                continue;
            }
        }
        if (rest.len < 3) break;
        const end = std.mem.findScalarPos(u8, rest, 2, '>') orelse break;
        try tags.writer.writeAll(rest[0 .. end + 1]);
        rest = rest[end + 1 ..];
    }
    try plain.writer.writeAll(rest);
    try out.writeAll(plain.written());
    // With no tags to delete, sam's undo restores the removed comments.
    try out.writeAll(if (tags.written().len != 0) tags.written() else comments.written());
}

fn msgBody(a: Alloc, m: *const mailbox.Message, out: *Io.Writer) !void {
    if (std.mem.eql(u8, m.mime, "text/html")) return htmlBody(a, m.body, out);
    if (std.mem.startsWith(u8, m.mime, "text/") or std.mem.startsWith(u8, m.mime, "message/")) return out.writeAll(m.body);
    if (std.mem.eql(u8, m.mime, "multipart/related")) {
        for (m.parts.items[0..@min(2, m.parts.items.len)]) |part| {
            if (std.mem.eql(u8, part.mime, "text/plain")) return out.writeAll(part.body);
        }
        return;
    }
    try out.print("{s}\n", .{m.mime});
}
pub fn msgcat(io: Io, gpa: Alloc, env: *const Env, args: Args, out: *Io.Writer) !u8 {
    if (args.len == 0) {
        try out.writeAll("usage: msgcat mail/mbox/msgn\n");
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = load(io, a, env, args[0]) catch {
        try out.print("no such message {s}\n", .{args[0]});
        return 2;
    };
    const msg = try mailbox.Message.parse(a, raw, 0);
    try out.writeAll(msg.unixheader);
    try out.writeAll(try mailbox.words(a, msg.header));
    try out.writeByte('\n');
    try msgBody(a, &msg, out);
    try out.writeByte('\n');
    return 0;
}

test "msgcat keeps unmatched HTML delimiters in the text view" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try htmlBody(arena.allocator(), "a<b>c</b><", &out);
    try std.testing.expectEqualStrings("a<b>c</b><ac<<b></b>", out.buffered());
}
