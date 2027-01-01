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
fn text(w: *Io.Writer, data: Str, stamp: bool) !bool {
    // body() handles the separator before scanning the rest for high bytes.
    const tail = data[@min(1, data.len)..];
    if (stamp) {
        const ascii = for (tail) |c| {
            if (!std.ascii.isAscii(c)) break false;
        } else true;
        try w.print("Content-Type: text/plain; charset=\"{s}\"\nContent-Transfer-Encoding: {s}\n", .{ if (ascii) "US-ASCII" else "UTF-8", if (ascii) "7bit" else "8bit" });
    }
    try w.writeByte('\n');
    const bytes = if (data.len > 0 and (data[0] == '\n' or data[0] == 0)) tail else data;
    try w.writeAll(bytes);
    return bytes.len == 0 or bytes[bytes.len - 1] == '\n';
}

const display_types = [_]struct { ext: Str, kind: Str }{
    .{ .ext = "txt", .kind = "text/plain" },
    .{ .ext = "html", .kind = "text/html" },
    .{ .ext = "htm", .kind = "text/html" },
    .{ .ext = "tsv", .kind = "text/tab-separated-values" },
    .{ .ext = "rtx", .kind = "text/richtext" },
    .{ .ext = "txt", .kind = "message/rfc822" },
};

fn builtinType(path: Str) ?Str {
    const dot = std.mem.findScalar(u8, path, '.') orelse return null;
    for (display_types) |entry| if (eq(path[dot + 1 ..], entry.ext)) return entry.kind;
    return null;
}

fn plan9Root(io: Io, a: Alloc, env: *const Env) !?Str {
    if (env.get("PLAN9")) |dir| return dir;
    const dir = std.process.executableDirPathAlloc(io, a) catch return null;
    return try std.fs.path.resolve(a, &.{ dir, ".." });
}

// marshal reads #9/lib/mimetype once, after trying built-in extensions.
// Keys refer to the tokenized file in the draft arena.
const MimeTypes = struct {
    loaded: bool = false,
    types: std.StringHashMapUnmanaged(Str) = .empty,

    fn load(m: *MimeTypes, io: Io, a: Alloc, env: *const Env) !void {
        m.loaded = true;
        const root = (try plan9Root(io, a, env)) orelse return;
        const path = try @import("path.zig").unsharp(a, root, "#9/lib/mimetype");
        var file = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch return;
        while (std.mem.findScalar(u8, file, '\n')) |end| {
            if (end >= @import("bio.zig").buffer_size) break;
            const line = file[0..end];
            file = file[end + 1 ..];
            var fields: [6]Str = undefined;
            if (@import("fields.zig").tokenize(line, &fields) < 4) continue;
            if (fields[0].len == 0 or eq(fields[0], "-") or eq(fields[1], "-") or eq(fields[2], "-")) continue;
            const ext = fields[0][1..];
            if (m.types.contains(ext)) continue;
            const kind = try std.mem.concat(a, u8, &.{ fields[1], "/", fields[2] });
            validate(kind) catch continue;
            try m.types.put(a, ext, kind[0..@min(255, kind.len)]);
        }
    }

    fn lookup(m: *MimeTypes, io: Io, a: Alloc, env: *const Env, path: Str) !?Str {
        const dot = std.mem.findScalar(u8, path, '.') orelse return null;
        if (!m.loaded) try m.load(io, a, env);
        return m.types.get(path[dot + 1 ..]);
    }
};

fn canDisplay(kind: Str, external: bool) bool {
    // External entries enable display only for text/plain, even for aliases
    // of a built-in display type such as text/html.
    return if (external) eq(kind, "text/plain") else for (display_types) |entry| {
        if (std.mem.startsWith(u8, kind, entry.kind)) break true;
    } else false;
}

fn filename(w: *Io.Writer, name: Str) !void {
    const quote = for (name) |c| {
        if (c <= ' ' or c >= 128 or c == '"' or c == '\\') break true;
    } else name.len == 0;
    if (!quote) return w.writeAll(name);
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

// Acme Mail names refer to the local mail namespace. Continue to prefer
// regular files for explicit attachments, as marshal's mopen does.
const Mail = struct {
    env: *const Env,
    user: Str,

    // mboxpath uses the user's mail directory when it exists, even if
    // the particular file is absent. Otherwise use the Plan 9 mail tree.
    fn mailboxFile(mail: Mail, io: Io, a: Alloc, user: Str, name: Str) !?Str {
        if (!@import("post9p.zig").validName(user) or std.mem.findScalar(u8, user, ':') != null) return null;
        const env = mail.env;
        const dir = blk: {
            if (eq(user, mail.user)) {
                if (env.get("home") orelse env.get("HOME") orelse env.get("USERPROFILE")) |home| {
                    if (home.len != 0) {
                        const path = try std.fs.path.join(a, &.{ home, "mail" });
                        if (Io.Dir.cwd().access(io, path, .{})) |_| break :blk path else |_| {}
                    }
                }
            }
            const root = (try plan9Root(io, a, env)) orelse return null;
            break :blk try std.fs.path.join(a, &.{ root, "mail", "box", user });
        };
        return try std.fs.path.join(a, &.{ dir, name });
    }

    fn headers(mail: Mail, io: Io, a: Alloc, user: Str) !Str {
        const path = try mail.mailboxFile(io, a, user, "headers") orelse return "";
        return Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch "";
    }

    fn read(mail: Mail, io: Io, a: Alloc, path: Str, buffer: ?[]u8) !Str {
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
        if (buffer) |buf| {
            var file = s.client.file();
            return buf[0..try file.readn(buf)];
        }
        var result = Io.Writer.Allocating.init(a);
        while (true) {
            const bytes = try s.client.read(result.written().len);
            if (bytes.len == 0) return result.written();
            try result.writer.writeAll(bytes);
        }
    }
};

fn attachment(io: Io, a: Alloc, item: Attachment, mail: ?Mail, types: *MimeTypes, w: *Io.Writer, last_lf: *bool) !void {
    var buf: [6100]u8 = undefined;
    var message = false;
    const data = Io.Dir.cwd().readFileAlloc(io, item.path, a, .unlimited) catch |err| blk: {
        if (err != error.FileNotFound or mail == null or !std.mem.startsWith(u8, item.path, "Mail/")) return err;
        const leaf = std.fs.path.basename(item.path);
        message = eq(leaf, "raw") or eq(leaf, "rawunix");
        break :blk try mail.?.read(io, a, item.path, null);
    };
    const known = item.kind orelse if (message) @as(?Str, "message/rfc822") else builtinType(item.path);
    const external = if (known == null and mail != null) try types.lookup(io, a, mail.?.env, item.path) else null;
    const kind = known orelse external orelse try @import("file.zig").mimeType(io, item.path, data, &buf);
    if (eq(kind, "mime")) return w.writeAll(data);
    if (!eq(kind, "text/plain")) try w.print("Content-Type: {s}\n", .{kind});
    if (item.show) try w.writeAll("Content-Disposition: inline\n") else {
        try w.writeAll("Content-Disposition: attachment; filename=");
        try filename(w, std.fs.path.basename(item.path));
        try w.writeByte('\n');
    }
    const bytes = if (eq(kind, "message/rfc822") and std.mem.startsWith(u8, data, "From ")) data[(std.mem.findScalar(u8, data, '\n') orelse return error.InvalidMessage) + 1 ..] else data;
    if (canDisplay(kind, external != null)) {
        last_lf.* = try text(w, bytes, eq(kind, "text/plain"));
        return;
    }
    last_lf.* = true;
    try w.writeAll("Content-Transfer-Encoding: base64\n\n");
    var chunks = std.mem.window(u8, bytes, 54, 54);
    while (chunks.next()) |part| {
        var encoded: [72]u8 = undefined;
        try w.writeAll(std.base64.standard.Encoder.encode(&encoded, part));
        try w.writeByte('\n');
    }
}
// The personal names file belongs to the login, even when upasname
// overrides the sender. The first definition with a target wins.
const Aliases = struct {
    map: std.StringHashMapUnmanaged([]const Str) = .empty,

    fn load(mail: Mail, io: Io, a: Alloc) !Aliases {
        const path = try mail.mailboxFile(io, a, mail.user, "names") orelse return .{};
        const strings = @import("string.zig");
        var stack = strings.InputStack.init(a, io, Io.Dir.cwd(), path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return .{},
        };
        defer stack.deinit();
        var aliases: Aliases = .{};
        var line = try strings.String.init(a, 128);
        defer line.deinit();
        while (true) {
            try line.restart();
            _ = try stack.next(&line) orelse break;
            try line.restart();
            const key = line.parse() orelse continue;
            if (aliases.map.contains(key)) continue;
            var targets: std.ArrayList(Str) = .empty;
            while (line.parse()) |target| try targets.append(a, try a.dupe(u8, target));
            if (targets.items.len != 0) try aliases.map.put(a, try a.dupe(u8, key), targets.items);
        }
        return aliases;
    }
};

// C rexpand performs up to 32 substitutions, then unique keeps the
// first occurrence. Revisiting a subtree at the same depth cannot add
// any new recipients, even for cyclic or branching definitions.
const Recipients = struct {
    aliases: *const Aliases,
    expanded: std.StringHashMapUnmanaged(u32) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn add(r: *Recipients, a: Alloc, w: *Io.Writer, item: Str, depth: u8) !void {
        if (depth < 32) {
            if (r.aliases.map.get(item)) |targets| {
                const bit = @as(u32, 1) << @intCast(depth);
                const entry = try r.expanded.getOrPutValue(a, item, 0);
                if (entry.value_ptr.* & bit != 0) return;
                entry.value_ptr.* |= bit;
                for (targets) |target| try r.add(a, w, target, depth + 1);
                return;
            }
        }
        const i = r.seen.count();
        if ((try r.seen.getOrPut(a, item)).found_existing) return;
        try validate(item);
        if (i != 0) try w.writeAll(if (i % 8 == 0) ",\n\t" else ", ");
        try w.writeAll(item);
    }
};

fn addresses(a: Alloc, w: *Io.Writer, label: Str, items: anytype, aliases: *const Aliases) !void {
    if (items.len == 0) return;
    try w.print("{s}: ", .{label});
    var recipients = Recipients{ .aliases = aliases };
    for (items) |item| try recipients.add(a, w, item, 0);
    try w.writeByte('\n');
}
// Unlike command-line lists, expandline keeps duplicate targets. Only
// the first takes the place of the original address in its display name.
const HeaderExpansion = struct {
    aliases: *const Aliases,
    writer: *Io.Writer,
    suffix: ?Str,
    // Bound the output of branching cycles, which double on every round.
    remaining: usize = 1 << 20,

    fn append(e: *HeaderExpansion, name: Str, depth: u8) !void {
        if (depth < 32) {
            if (e.aliases.map.get(name)) |targets| {
                for (targets) |target| try e.append(target, depth + 1);
                return;
            }
        }
        if (e.remaining == 0) return error.TooManyRecipients;
        e.remaining -= 1;
        if (depth != 0) try validate(name);
        if (e.suffix) |suffix| {
            try e.writer.writeAll(name);
            try e.writer.writeAll(suffix);
            e.suffix = null;
        } else try e.writer.print(", {s}", .{name});
    }
};

// Track the last word of each mailbox as in get822token. Keep surrounding
// whitespace, comments, quoting and folds byte-for-byte. Bcc is parsed
// with a null writer so its addresses never enter the draft.
fn recipientHeader(w: ?*Io.Writer, aliases: *const Aliases, line: Str, prefix_len: usize) !void {
    var start: usize = 0;
    var i = prefix_len;
    while (true) {
        var words: usize = 0;
        var left = i;
        var right = i;
        var angle = false;
        var closed = false;
        while (i < line.len and line[i] != ',') {
            switch (line[i]) {
                ' ', '\t', '\r', '\n' => i += 1,
                '(' => {
                    i += 1;
                    while (i < line.len and line[i] != ')') : (i += 1) {
                        if (line[i] == '\\') i += 1;
                    }
                    if (i >= line.len) return error.InvalidAddress;
                    i += 1;
                },
                '<' => {
                    if (closed) return error.InvalidAddress;
                    angle = true;
                    words = 1;
                    i += 1;
                    left = i;
                    right = i;
                },
                '>' => {
                    if (!angle) return error.InvalidAddress;
                    angle = false;
                    closed = true;
                    i += 1;
                },
                else => {
                    if (closed or (angle and right != left)) return error.InvalidAddress;
                    if (!angle) words += 1;
                    left = i;
                    var quoted = false;
                    while (i < line.len) : (i += 1) {
                        const c = line[i];
                        if (!quoted and std.mem.findScalar(u8, " \t\r\n<>,", c) != null) break;
                        if (c == '"') quoted = !quoted;
                        if (c == '\\') {
                            i += 1;
                            if (i == line.len) return error.InvalidAddress;
                        }
                    }
                    right = i;
                },
            }
        }
        if (angle or words != 1) return error.InvalidAddress;
        if (w) |writer| {
            try writer.writeAll(line[start..left]);
            var expansion = HeaderExpansion{ .aliases = aliases, .writer = writer, .suffix = line[right..i] };
            try expansion.append(line[left..right], 0);
        }
        if (i == line.len) break;
        start = i;
        i += 1;
    }
    if (w) |writer| try writer.writeByte('\n');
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
};

// Drafts can begin with prose containing a colon. The user's standard
// headers instead accept any field name and copy Subject verbatim.
fn readHeaders(w: *Io.Writer, input: Str, mode: enum { draft, recipients, standard }, h: *Headers, aliases: *const Aliases) !Str {
    var body = input;
    const limit = @import("bio.zig").buffer_size;
    while (body.len != 0) {
        // A failed Brdline before the first header leaves a partial line
        // for body(). After a complete header, C returns Nobody instead.
        const end = std.mem.findScalar(u8, body[0..@min(limit, body.len)], '\n') orelse
            return if (body.len == input.len) body else "";
        const first = body[0..end];
        if (std.mem.findScalar(u8, first, ':') == null) break;
        const prefix = for ([_]Str{ "from:", "to:", "cc:", "bcc:", "reply-to:", "in-reply-to:", "sender:", "date:", "subject:", "priority:", "message-id:", "mime-", "content-", "x-", "precedence" }) |key| {
            if (std.ascii.startsWithIgnoreCase(first, key)) break key;
        } else if (mode == .standard) @as(Str, "") else break;
        var n = end + 1;
        while (n < body.len and (body[n] == ' ' or body[n] == '\t')) {
            const e = std.mem.findScalar(u8, body[n..], '\n') orelse break;
            if (e >= limit) break;
            n += e + 1;
        }
        const line = body[0 .. n - 1];
        body = body[n..];
        if (eq(prefix, "from:")) h.from = true;
        if (eq(prefix, "date:")) h.date = true;
        if (eq(prefix, "to:")) h.to = true;
        if (eq(prefix, "cc:")) h.cc = true;
        if (mode == .recipients and (eq(prefix, "to:") or eq(prefix, "cc:") or eq(prefix, "bcc:"))) {
            try recipientHeader(if (eq(prefix, "bcc:")) null else w, aliases, line, prefix.len);
            h.recipient = true;
            continue;
        }
        if (eq(prefix, "subject:")) {
            h.subject = true;
            if (mode == .standard) try w.writeAll(line) else try subjectHeader(w, line);
        } else try w.writeAll(line);
        try w.writeByte('\n');
    }
    return body;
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
    fn replyId(d: *Draft, io: Io, a: Alloc, path: Str, buf: *[255]u8) !Str {
        if (d.mail != null and std.mem.startsWith(u8, path, "Mail/")) {
            const id_file = try std.fmt.allocPrint(a, "{s}/messageid", .{std.mem.trimEnd(u8, path, "/")});
            return d.mail.?.read(io, a, id_file, buf);
        }
        // Offline drafts can also reply to an ordinary message file.
        const original = try Message.parse(a, try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited), 0);
        return original.field("message-id");
    }

    fn write(d: *Draft, io: Io, a: Alloc, recipients: Args, input: Str, w: *Io.Writer) !void {
        const aliases: Aliases = if (d.mail) |mail| try Aliases.load(mail, io, a) else .{};
        var h: Headers = .{};
        const body = try readHeaders(w, input, if (d.header_addresses) .recipients else .draft, &h, &aliases);
        if (d.header_addresses and !h.recipient) return error.NoRecipients;
        if (!d.no_input) {
            if (d.mail) |mail| _ = try readHeaders(w, try mail.headers(io, a, d.from), .standard, &h, &aliases);
        }
        if (!h.date) {
            try w.writeAll("Date: ");
            try @import("calendar.zig").mailDate(io, Io.Timestamp.now(io, .real).toSeconds(), w);
        }
        if (!h.from) try w.print("From: {s}\n", .{d.from});
        if (!h.to) try addresses(a, w, "To", recipients, &aliases);
        if (!h.cc and !d.header_addresses) try addresses(a, w, "CC", d.cc.items, &aliases);
        if (!h.subject) if (d.subject) |title| try w.print("Subject: {s}\n", .{title});
        if (d.reply) |file| {
            // printinreplyto is best effort. A vanished message should
            // not prevent composing the rest of a reply.
            var buf: [255]u8 = undefined;
            const id = d.replyId(io, a, file, &buf) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => "",
            };
            try validate(id);
            if (id.len != 0) try w.print("In-Reply-To: {s}\n", .{id});
        }
        try w.writeAll("MIME-Version: 1.0\n");
        var boundary: [31]u8 = undefined;
        if (d.attachments.items.len > 0) {
            boundary = @import("mimeboundary.zig").make(io);
            try w.print("Content-Type: multipart/mixed;\n\tboundary=\"{s}\"\n\nThis is a multi-part message in MIME format.\n--{s}\nContent-Disposition: inline\n", .{ boundary, boundary });
        }
        var types: MimeTypes = .{};
        var last_lf = false;
        if (d.no_input) {
            try w.writeByte('\n');
        } else if (body.len != 0) {
            last_lf = try text(w, body, true);
        }
        for (d.attachments.items) |item| {
            if (!last_lf) try w.writeByte('\n');
            try w.print("--{s}\n", .{boundary});
            try attachment(io, a, item, d.mail, &types, w, &last_lf);
        }
        if (d.attachments.items.len > 0) {
            if (!last_lf) try w.writeByte('\n');
            try w.print("--{s}--\n", .{boundary});
        }
    }
};
pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const upasname = env.get("upasname") orelse "";
    var d = Draft{ .from = if (upasname.len == 0) user else upasname, .mail = .{ .env = env, .user = user } };
    try validate(d.from);
    var output: ?Str = null;
    var kind: ?Str = null;
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const option = args[0];
        args = args[1..];
        if (eq(option, "--")) break;
        for (option[1..], 2..) |flag, next| {
            switch (flag) {
                'n' => d.no_input = true,
                '8' => d.header_addresses = true,
                'o', 's', 'C', 't', 'R', 'a', 'A' => {
                    const value = if (next < option.len) option[next..] else blk: {
                        if (args.len == 0) return error.Usage;
                        const val = args[0];
                        args = args[1..];
                        break :blk val;
                    };
                    try validate(value);
                    switch (flag) {
                        'o' => output = value,
                        's' => d.subject = value,
                        'C' => {
                            if (d.cc.items.len >= 31) return error.TooManyCc;
                            try d.cc.append(a, value);
                        },
                        't' => kind = value,
                        'R' => d.reply = value,
                        'a', 'A' => {
                            try d.attachments.append(a, .{ .path = value, .kind = kind, .show = flag == 'A' });
                            kind = null;
                        },
                        else => unreachable,
                    }
                    break;
                },
                else => return error.Usage,
            }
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
    // Nomessage exits before opening the output. -8 still has to check
    // for missing recipients, while -n explicitly requests an empty body.
    if (!d.no_input and !d.header_addresses and input.len == 0 and d.attachments.items.len == 0) return 0;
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
    try d.cc.append(a, "ignored@example.invalid");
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

test "marshal chooses built-in extensions and quotes attachment names like %Z" {
    const t = std.testing;
    try t.expectEqualStrings("text/plain", builtinType("notes.txt").?);
    try t.expectEqualStrings("text/html", builtinType("sub/page.htm").?);
    try t.expectEqualStrings("text/tab-separated-values", builtinType("data.tsv").?);
    try t.expect(builtinType("a.b.tsv") == null);
    var w = Io.Writer.Allocating.init(t.allocator);
    defer w.deinit();
    try filename(&w.writer, "basic.txt");
    try t.expectEqualStrings("basic.txt", w.written());
    w.clearRetainingCapacity();
    try filename(&w.writer, "a\"b\\c");
    try t.expectEqualStrings("\"a\\\"b\\\\c\"", w.written());
    w.clearRetainingCapacity();
    try filename(&w.writer, "Café");
    try t.expectEqualStrings("\"Café\"", w.written());
}

test "marshal uses body separators and base64 for non-display text attachments" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .from = "author" };
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\n\nbody", &w.writer);
    try t.expect(std.mem.endsWith(u8, w.written(), "\n\nbody"));
    w.clearRetainingCapacity();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "event", .data = "\nabc" });
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "event" });
    try d.attachments.append(a, .{ .path = path, .kind = "text/plain", .show = true });
    try d.attachments.append(a, .{ .path = path, .kind = "text/calendar", .show = false });
    d.no_input = true;
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\n", &w.writer);
    const field = std.mem.cut(u8, w.written(), "boundary=\"").?[1];
    const boundary = std.mem.sliceTo(field, '"');
    try t.expectEqual(31, boundary.len);
    try t.expectEqualStrings("upas-", boundary[0..5]);
    for (boundary[5..]) |c| try t.expect(std.ascii.isLower(c));
    const delimiter = try std.mem.concat(a, u8, &.{ "--", boundary });
    var parts = std.mem.splitSequence(u8, w.written(), delimiter);
    _ = parts.next();
    try t.expect(std.mem.endsWith(u8, parts.next().?, "\nContent-Disposition: inline\n\n\n"));
    try t.expect(std.mem.endsWith(u8, parts.next().?, "\nContent-Disposition: inline\nContent-Type: text/plain; charset=\"US-ASCII\"\nContent-Transfer-Encoding: 7bit\n\nabc\n"));
    try t.expect(std.mem.endsWith(u8, parts.next().?, "\nContent-Type: text/calendar\nContent-Disposition: attachment; filename=event\nContent-Transfer-Encoding: base64\n\nCmFiYw==\n"));
    try t.expectEqualStrings("--\n", parts.next().?);
    try t.expect(parts.next() == null);
}

test "marshal loads the first complete matching lib/mimetype record once per draft" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "lib");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "lib/mimetype", .data = ".doc - - -\n.doc test 'custom' -\n.doc text plain -\n.new text html -\n.c text plain -\n.bad test short\n.end test missing -" });
    var env = Env.init(a);
    try env.put("PLAN9", try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path }));
    var types: MimeTypes = .{};
    try t.expect(try types.lookup(t.io, a, &env, "no_suffix") == null);
    try t.expect(!types.loaded);
    try t.expectEqualStrings("test/custom", (try types.lookup(t.io, a, &env, "file.doc")).?);
    try tmp.dir.deleteFile(t.io, "lib/mimetype");
    const html = (try types.lookup(t.io, a, &env, "file.new")).?;
    try t.expectEqualStrings("text/html", html);
    try t.expect(!canDisplay(html, true));
    try t.expect(canDisplay(html, false));
    try t.expect(canDisplay((try types.lookup(t.io, a, &env, "file.c")).?, true));
    for ([_]Str{ "file.bad", "file.end", "file.DOC", "a.b.doc" }) |name| {
        try t.expect(try types.lookup(t.io, a, &env, name) == null);
    }
    var missing: MimeTypes = .{};
    try t.expect(try missing.lookup(t.io, a, &env, "file.doc") == null);
}

test "marshal appends user headers after draft headers and before generated defaults" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    var env = Env.init(a);
    try env.put("HOME", try std.fs.path.join(a, &.{ root, "user" }));
    try env.put("PLAN9", root);
    try tmp.dir.createDirPath(t.io, "mail/box/author");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/box/author/headers", .data = "X-Source: fallback\n" });
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .mail = .{ .env = &env, .user = "author" }, .from = "author", .subject = "generated" };
    try t.expectEqualStrings("X-Source: fallback\n", try d.mail.?.headers(t.io, a, d.from));
    try tmp.dir.createDirPath(t.io, "user/mail");
    try t.expectEqualStrings("", try d.mail.?.headers(t.io, a, d.from));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "user/mail/headers", .data = "Custom: abc\n\tmore\nSubject: Café\nFrom: real\nDate: fixed\n\nX-Ignore: no\n" });
    try d.write(t.io, a, &.{"reader"}, "X-Draft: yes\n\nbody\n", &w.writer);
    try t.expectEqualStrings("X-Draft: yes\nCustom: abc\n\tmore\nSubject: Café\nFrom: real\nDate: fixed\nTo: reader\nMIME-Version: 1.0\n" ++
        "Content-Type: text/plain; charset=\"US-ASCII\"\nContent-Transfer-Encoding: 7bit\n\nbody\n", w.written());
    w.clearRetainingCapacity();
    d.no_input = true;
    try d.write(t.io, a, &.{"reader"}, "", &w.writer);
    try t.expect(std.mem.endsWith(u8, w.written(), "\nFrom: author\nTo: reader\nSubject: generated\nMIME-Version: 1.0\n\n"));
}

test "marshal groups options and folds unique recipients in their original order" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("upasname", "");
    var w = Io.Writer.Allocating.init(t.allocator);
    defer w.deinit();
    try t.expectEqual(0, try run(t.io, t.allocator, &env, "dummy", &.{ "-o-", "-nnCz", "-Cz", "-CZ", "-sfoo", "--", "a", "b", "a", "A", "-n" }, &w.writer));
    try t.expect(std.mem.endsWith(u8, w.written(), "\nFrom: dummy\nTo: a, b, A, -n\nCC: z, Z\nSubject: foo\nMIME-Version: 1.0\n\n"));
    w.clearRetainingCapacity();
    try t.expectEqual(0, try run(t.io, t.allocator, &env, "dummy", &.{ "-no", "-", "a", "b", "b", "c", "d", "e", "f", "g", "h", "i" }, &w.writer));
    try t.expect(std.mem.indexOf(u8, w.written(), "To: a, b, c, d, e, f, g, h,\n\ti\n") != null);
    try t.expectError(error.Usage, run(t.io, t.allocator, &env, "dummy", &.{ "-o-", "-n8" }, &w.writer));
    try t.expectError(error.Usage, run(t.io, t.allocator, &env, "dummy", &.{ "-o-", "-ns" }, &w.writer));
    const cc: [31][:0]const u8 = @splat("-Cz");
    const args = [_][:0]const u8{"-no-"} ++ cc ++ [_][:0]const u8{"a"};
    w.clearRetainingCapacity();
    try t.expectEqual(0, try run(t.io, t.allocator, &env, "dummy", &args, &w.writer));
    try t.expect(std.mem.endsWith(u8, w.written(), "To: a\nCC: z\nMIME-Version: 1.0\n\n"));
    try t.expectError(error.TooManyCc, run(t.io, t.allocator, &env, "dummy", &([_][:0]const u8{"-Cz"} ++ args), &w.writer));
}

test "marshal expands the login's personal names recursively before To and CC folding" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    var env = Env.init(a);
    try env.put("HOME", root);
    try env.put("PLAN9", root);
    try tmp.dir.createDirPath(t.io, "mail");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "extra", .data = "team person Second\n" });
    const names = try std.fmt.allocPrint(a, "#include {s}/extra\nteam ignored\nperson First First\npair \"A B\" 'C D'\none two\ntwo three\nthree one\nbranch branch branch\n", .{root});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/names", .data = names });
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .mail = .{ .env = &env, .user = "login" }, .from = "author" };
    try d.cc.append(a, "team");
    try d.write(t.io, a, &.{ "team", "Person", "person", "pair", "one", "branch" }, "Date: fixed\n", &w.writer);
    try t.expectEqualStrings("Date: fixed\nFrom: author\nTo: First, Second, Person, A B, C D, three, branch\nCC: First, Second\nMIME-Version: 1.0\n", w.written());
    w.clearRetainingCapacity();
    d.header_addresses = true;
    try d.write(t.io, a, &.{}, "To: Name <team>\nBcc: pair\nDate: fixed\n", &w.writer);
    try t.expectEqualStrings("To: Name <First>, First, Second\nDate: fixed\nFrom: author\nMIME-Version: 1.0\n", w.written());
}

test "marshal -8 expands each mailbox in place, preserving comments and duplicate targets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aliases: Aliases = .{};
    try aliases.map.put(a, "team", &.{ "person", "Second" });
    try aliases.map.put(a, "person", &.{ "First", "First" });
    var w = Io.Writer.Allocating.init(a);
    var h: Headers = .{};
    const body = try readHeaders(&w.writer, "To: \"Family, first\" <team> (x),\n\tperson (comment)\nCC: < team >, team(x)\nBcc: person\n\nbody", .recipients, &h, &aliases);
    try t.expectEqualStrings("To: \"Family, first\" <First> (x), First, Second,\n\tFirst (comment), First\nCC: < First >, First, Second, team(x)\n", w.written());
    try t.expectEqualStrings("\nbody", body);
    try t.expect(h.to and h.cc and h.recipient);
    for ([_]Str{ "To: team,\n", "Cc: a b\n", "Bcc: (only comment)\n", "To: <a b>\n", "To: <invalid\n", "To: team (unclosed\n", "Bcc: x\\\n" }) |bad| {
        try t.expectError(error.InvalidAddress, readHeaders(&w.writer, bad, .recipients, &h, &aliases));
    }
}

test "marshal keeps local reply support and omits unavailable reply IDs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var d = Draft{ .from = "author", .reply = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "original" }) };
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\n", &w.writer);
    try t.expectEqualStrings("Date: fixed\nFrom: author\nTo: reader\nMIME-Version: 1.0\n", w.written());
    w.clearRetainingCapacity();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "original", .data = "Message-ID: <one@example.invalid>\n\ntext\n" });
    try d.write(t.io, a, &.{"reader"}, "Date: fixed\n", &w.writer);
    try t.expectEqualStrings("Date: fixed\nFrom: author\nTo: reader\nIn-Reply-To: <one@example.invalid>\nMIME-Version: 1.0\n", w.written());
}

test "marshal distinguishes partial first lines from EOF after complete headers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(arena.allocator());
    const overlong: [8192]u8 = @splat('a');
    for ([_]Str{ "body", " body", "Subject: partly typed", &overlong, overlong ++ "\n" }) |tail| {
        var h: Headers = .{};
        try t.expectEqualStrings(tail, try readHeaders(&w.writer, tail, .draft, &h, &.{}));
        const input = try std.mem.concat(arena.allocator(), u8, &.{ "Date: fixed\n", tail });
        try t.expectEqualStrings("", try readHeaders(&w.writer, input, .draft, &h, &.{}));
        try t.expectEqualStrings("Date: fixed\n", w.written());
        w.clearRetainingCapacity();
        const separated = try std.mem.concat(arena.allocator(), u8, &.{ "Date: fixed\n\n", tail });
        try t.expectEqualStrings(separated["Date: fixed\n".len..], try readHeaders(&w.writer, separated, .draft, &h, &.{}));
        w.clearRetainingCapacity();
    }
}
