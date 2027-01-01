// Compose Upas MIME drafts. Transport is separate from draft generation.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const Message = @import("mailbox.zig").Message;
const Attachment = struct { path: Str, kind: ?Str, show: bool };
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn validate(s: Str) !void {
    if (std.mem.findAny(u8, s, "\n\r\x00") != null) return error.InvalidHeader;
}
fn text(w: *Io.Writer, data: Str, stamp: bool) !void {
    if (stamp) {
        const ascii = for (data) |c| {
            if (!std.ascii.isAscii(c)) break false;
        } else true;
        try w.print("Content-Type: text/plain; charset=\"{s}\"\nContent-Transfer-Encoding: {s}\n", .{ if (ascii) "US-ASCII" else "UTF-8", if (ascii) "7bit" else "8bit" });
    }
    try w.writeByte('\n');
    try w.writeAll(data);
    if (data.len != 0 and !std.mem.endsWith(u8, data, "\n")) try w.writeByte('\n');
}
// Acme Mail names refer to the local mail namespace. Continue to prefer
// regular files for explicit attachments, as marshal's mopen does.
const Mail = struct {
    env: *const Env,
    user: Str,

    fn read(mail: Mail, io: Io, a: Alloc, path: Str) !Str {
        if (!std.mem.startsWith(u8, path, "Mail/")) return error.InvalidMailboxPath;
        var parts = std.mem.splitScalar(u8, path[5..], '/');
        while (parts.next()) |part| if (!@import("post9p.zig").validName(part)) return error.InvalidMailboxPath;
        const ns = try @import("namespace.zig").getns(io, a, mail.user, mail.env.get("NAMESPACE"), mail.env.get("DISPLAY"));
        const address = try std.fmt.allocPrint(a, "unix!{s}/mail", .{ns});
        var s: @import("client.zig").Session = undefined;
        try s.connect(io, address, mail.user, "", false);
        defer s.close(io);
        try s.client.walk(path[5..]);
        try s.client.open(0);
        var result = Io.Writer.Allocating.init(a);
        while (true) {
            const bytes = try s.client.read(result.written().len);
            if (bytes.len == 0) return result.written();
            try result.writer.writeAll(bytes);
        }
    }
};

fn attachment(io: Io, a: Alloc, item: Attachment, mail: ?Mail, w: *Io.Writer) !void {
    var buf: [6100]u8 = undefined;
    var message = false;
    const data = Io.Dir.cwd().readFileAlloc(io, item.path, a, .unlimited) catch |err| blk: {
        if (err != error.FileNotFound or mail == null or !std.mem.startsWith(u8, item.path, "Mail/")) return err;
        const leaf = std.fs.path.basename(item.path);
        message = eq(leaf, "raw") or eq(leaf, "rawunix");
        break :blk try mail.?.read(io, a, item.path);
    };
    const kind = item.kind orelse if (message) @as(Str, "message/rfc822") else try @import("file.zig").mimeType(io, item.path, data, &buf);
    if (eq(kind, "mime")) return w.writeAll(data);
    if (!eq(kind, "text/plain")) try w.print("Content-Type: {s}\n", .{kind});
    if (item.show) try w.writeAll("Content-Disposition: inline\n") else {
        try w.writeAll("Content-Disposition: attachment; filename=\"");
        for (std.fs.path.basename(item.path)) |c| {
            if (c == '"' or c == '\\') try w.writeByte('\\');
            try w.writeByte(c);
        }
        try w.writeAll("\"\n");
    }
    if (std.mem.startsWith(u8, kind, "text/")) return text(w, data, eq(kind, "text/plain"));
    if (eq(kind, "message/rfc822")) {
        const bytes = if (std.mem.startsWith(u8, data, "From ")) data[(std.mem.findScalar(u8, data, '\n') orelse return error.InvalidMessage) + 1 ..] else data;
        return text(w, bytes, false);
    }
    try w.writeAll("Content-Transfer-Encoding: base64\n\n");
    var chunks = std.mem.window(u8, data, 54, 54);
    while (chunks.next()) |part| {
        var encoded: [72]u8 = undefined;
        try w.writeAll(std.base64.standard.Encoder.encode(&encoded, part));
        try w.writeByte('\n');
    }
}
fn addresses(w: *Io.Writer, label: Str, items: []const Str) !void {
    if (items.len == 0) return;
    try w.print("{s}: ", .{label});
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeAll(if (i % 8 == 0) ",\n\t" else ", ");
        try w.writeAll(item);
    }
    try w.writeByte('\n');
}
// mksubject uses a 1024-byte C string, reserving the last byte for NUL.
// Only subjects read from the draft use this encoding. -s is literal.
fn subjectHeader(w: *Io.Writer, line: Str) !void {
    for (line) |b| {
        if (b >= 128) break;
    } else return w.writeAll(line);
    const value = std.mem.trimStart(u8, line["Subject:".len..], " ");
    const hex = "0123456789ABCDEF";
    var buf: [1023]u8 = undefined;
    var encoded = Io.Writer.fixed(&buf);
    try encoded.writeAll("Subject: =?utf-8?q?");
    for (value) |c| {
        if (c == '_' or c == '\t' or c == '=' or c == '?' or c >= 128) {
            encoded.writeAll(&.{ '=', hex[c >> 4], hex[c & 15] }) catch break;
        } else encoded.writeByte(if (c == ' ') '_' else c) catch break;
    }
    encoded.writeAll("?=") catch {};
    try w.writeAll(encoded.buffered());
}

const Headers = struct {
    from: bool = false,
    to: bool = false,
    cc: bool = false,
    date: bool = false,
    subject: bool = false,
    recipient: bool = false,
    body: Str,
};

// A draft can start directly with prose. marshal.c stops on the first
// unrecognized line, even when that line contains a colon.
fn readHeaders(w: *Io.Writer, input: Str, header_addresses: bool) !Headers {
    var h = Headers{ .body = input };
    const limit = @import("bio.zig").buffer_size;
    while (std.mem.findScalar(u8, h.body, '\n')) |end| {
        if (end >= limit) break;
        const first = h.body[0..end];
        if (std.mem.findScalar(u8, first, ':') == null) break;
        const prefix = for ([_]Str{ "from:", "to:", "cc:", "bcc:", "reply-to:", "in-reply-to:", "sender:", "date:", "subject:", "priority:", "message-id:", "mime-", "content-", "x-", "precedence" }) |key| {
            if (std.ascii.startsWithIgnoreCase(first, key)) break key;
        } else break;
        var n = end + 1;
        while (n < h.body.len and (h.body[n] == ' ' or h.body[n] == '\t')) {
            const e = std.mem.findScalar(u8, h.body[n..], '\n') orelse break;
            if (e >= limit) break;
            n += e + 1;
        }
        const line = h.body[0 .. n - 1];
        h.body = h.body[n..];
        if (eq(prefix, "to:") or eq(prefix, "cc:") or eq(prefix, "bcc:")) {
            if (std.mem.trim(u8, line[prefix.len..], " \t\r\n").len != 0) h.recipient = true;
            if (header_addresses and eq(prefix, "bcc:")) continue;
        }
        if (eq(prefix, "from:")) h.from = true;
        if (eq(prefix, "date:")) h.date = true;
        if (eq(prefix, "to:")) h.to = true;
        if (eq(prefix, "cc:")) h.cc = true;
        if (eq(prefix, "subject:")) {
            h.subject = true;
            try subjectHeader(w, line);
        } else try w.writeAll(line);
        try w.writeByte('\n');
    }
    return h;
}

const Draft = struct {
    subject: ?Str = null,
    cc: std.ArrayList(Str) = .empty,
    attachments: std.ArrayList(Attachment) = .empty,
    from: Str,
    reply: ?Str = null,
    mail: ?Mail = null,
    header_addresses: bool = false,
    no_input: bool = false,
    fn write(d: *Draft, io: Io, a: Alloc, recipients: Args, input: Str, w: *Io.Writer) !void {
        const h = try readHeaders(w, input, d.header_addresses);
        if (d.header_addresses and !h.recipient) return error.NoRecipients;
        if (!h.date) {
            try w.writeAll("Date: ");
            try @import("calendar.zig").mailDate(io, Io.Timestamp.now(io, .real).toSeconds(), w);
        }
        if (!h.from) try w.print("From: {s}\n", .{d.from});
        if (!h.to) {
            var to: std.ArrayList(Str) = .empty;
            for (recipients) |s| try to.append(a, s);
            try addresses(w, "To", to.items);
        }
        if (!h.cc) try addresses(w, "CC", d.cc.items);
        if (!h.subject) if (d.subject) |title| try w.print("Subject: {s}\n", .{title});
        if (d.reply) |file| {
            const id = if (d.mail != null and std.mem.startsWith(u8, file, "Mail/")) blk: {
                const id_file = try std.fmt.allocPrint(a, "{s}/messageid", .{std.mem.trimEnd(u8, file, "/")});
                break :blk try d.mail.?.read(io, a, id_file);
            } else blk: {
                const original = try Message.parse(a, try Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited), 0);
                break :blk original.field("message-id");
            };
            try validate(id);
            if (id.len != 0) try w.print("In-Reply-To: {s}\n", .{id});
        }
        try w.writeAll("MIME-Version: 1.0\n");
        var random: [16]u8 = undefined;
        io.random(&random);
        const boundary = try std.fmt.allocPrint(a, "upas-{x}", .{random});
        if (d.attachments.items.len > 0) try w.print("Content-Type: multipart/mixed;\n\tboundary=\"{s}\"\n\nThis is a multi-part message in MIME format.\n--{s}\nContent-Disposition: inline\n", .{ boundary, boundary });
        if (d.no_input) {
            try w.writeByte('\n');
        } else if (h.body.len != 0) {
            const body = if (h.body[0] == '\n') h.body[1..] else h.body;
            try text(w, body, true);
        }
        for (d.attachments.items) |item| {
            try w.print("--{s}\n", .{boundary});
            try attachment(io, a, item, d.mail, w);
        }
        if (d.attachments.items.len > 0) try w.print("--{s}--\n", .{boundary});
    }
};
pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d = Draft{ .from = env.get("upasname") orelse user, .mail = .{ .env = env, .user = user } };
    try validate(d.from);
    var output: ?Str = null;
    var kind: ?Str = null;
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const option = args[0];
        args = args[1..];
        if (eq(option, "--")) break;
        if (eq(option, "-n")) {
            d.no_input = true;
            continue;
        }
        if (eq(option, "-8")) {
            d.header_addresses = true;
            continue;
        }
        const value = if (option.len > 2) option[2..] else blk: {
            if (args.len == 0) return error.Usage;
            const val = args[0];
            args = args[1..];
            break :blk val;
        };
        try validate(value);
        switch (option[1]) {
            'o' => output = value,
            's' => d.subject = value,
            'C' => try d.cc.append(a, value),
            't' => kind = value,
            'R' => d.reply = value,
            'a', 'A' => {
                try d.attachments.append(a, .{ .path = value, .kind = kind, .show = option[1] == 'A' });
                kind = null;
            },
            else => return error.Usage,
        }
    }
    if (d.header_addresses != (args.len == 0) or (d.header_addresses and d.no_input)) return error.Usage;
    for (args) |s| try validate(s);
    const path = output orelse {
        std.debug.print("marshal: delivery unavailable, use -o file to save a draft\n", .{});
        return 1;
    };
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    const input = if (d.no_input) "" else try r.interface.allocRemaining(a, .unlimited);
    var result = Io.Writer.Allocating.init(a);
    try d.write(io, a, args, input, &result.writer);
    if (eq(path, "-")) try out.writeAll(result.written()) else {
        const file = try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, result.written());
    }
    return 0;
}
test "compose an offline draft with supplied headers and UTF-8 body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(arena.allocator());
    var d = Draft{ .from = "author", .subject = "test" };
    try d.write(std.testing.io, arena.allocator(), &.{"reader"}, "Date: Mon, 1 Jan 2024 00:00:00 +0000\n\nCafé\n", &w.writer);
    try std.testing.expectEqualStrings("Date: Mon, 1 Jan 2024 00:00:00 +0000\nFrom: author\nTo: reader\nSubject: test\nMIME-Version: 1.0\nContent-Type: text/plain; charset=\"UTF-8\"\nContent-Transfer-Encoding: 8bit\n\nCafé\n", w.written());
}

test "marshal offline -8 removes folded Bcc, encodes subjects and stops at prose" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .from = "author", .subject = "ignored", .header_addresses = true };
    try d.write(t.io, a, &.{}, "To: local@example.invalid\nBcc: hidden@example.invalid,\n\tother@example.invalid\n" ++
        "Date: fixed\nsUbJeCt:  A café? _=\t\n\tand Δ\nX-Test: yes\nNote: body\n\ntext\n", &w.writer);
    try t.expectEqualStrings("To: local@example.invalid\nDate: fixed\nSubject: =?utf-8?q?A_caf=C3=A9=3F_=5F=3D=09\n" ++
        "=09and_=CE=94?=\nX-Test: yes\nFrom: author\nMIME-Version: 1.0\n" ++
        "Content-Type: text/plain; charset=\"US-ASCII\"\nContent-Transfer-Encoding: 7bit\n\nNote: body\n\ntext\n", w.written());
    w.clearRetainingCapacity();
    try t.expectError(error.NoRecipients, d.write(t.io, a, &.{}, "Note: body\nTo: ignored\n", &w.writer));
}

test "marshal preserves literal ASCII and command line subjects and bounds encoded words" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .from = "author", .subject = "Café" };
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\nBcc: kept\nsubject:   ASCII?=\n", &w.writer);
    try t.expectEqualStrings("Date: fixed\nBcc: kept\nsubject:   ASCII?=\nFrom: author\nTo: reader\nMIME-Version: 1.0\n", w.written());
    w.clearRetainingCapacity();
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\n\nbody\n", &w.writer);
    try t.expect(std.mem.indexOf(u8, w.written(), "Subject: Café\n") != null);
    w.clearRetainingCapacity();
    const long: [1200]u8 = @splat('x');
    try subjectHeader(&w.writer, "Subject: é" ++ long);
    try t.expectEqual(1023, w.written().len);
}
