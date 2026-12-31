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
        const m = if (std.mem.startsWith(u8, input, "From ")) Message{ .raw = input, .rawbody = input } else try Message.parse(a, input, 0);
        if (d.header_addresses and m.field("to").len == 0 and m.field("cc").len == 0 and m.field("bcc").len == 0) return error.NoRecipients;
        if (m.header.len != 0) try w.writeAll(m.header);
        if (m.field("date").len == 0) {
            try w.writeAll("Date: ");
            try @import("calendar.zig").mailDate(io, Io.Timestamp.now(io, .real).toSeconds(), w);
        }
        if (m.field("from").len == 0) try w.print("From: {s}\n", .{d.from});
        if (m.field("to").len == 0) {
            var to: std.ArrayList(Str) = .empty;
            for (recipients) |s| try to.append(a, s);
            try addresses(w, "To", to.items);
        }
        if (m.field("cc").len == 0) try addresses(w, "CC", d.cc.items);
        if (m.field("subject").len == 0) if (d.subject) |title| try w.print("Subject: {s}\n", .{title});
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
        if (m.field("mime-version").len == 0) try w.writeAll("MIME-Version: 1.0\n");
        var random: [16]u8 = undefined;
        io.random(&random);
        const boundary = try std.fmt.allocPrint(a, "upas-{x}", .{random});
        if (d.attachments.items.len > 0) try w.print("Content-Type: multipart/mixed;\n\tboundary=\"{s}\"\n\nThis is a multi-part message in MIME format.\n--{s}\nContent-Disposition: inline\n", .{ boundary, boundary });
        if (d.no_input) try w.writeByte('\n') else try text(w, m.rawbody, m.field("content-type").len == 0);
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
