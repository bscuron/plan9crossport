// Local and 9P mailbox readers share the same in-memory message model.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const mailbox = @import("mailbox.zig");
const snprint = @import("format.zig").snprint;
const client = @import("client.zig");
const plumb = @import("plumb.zig");
const mail = @import("mail.zig");
const Message = mailbox.Message;
const eq = struct {
    fn same(x: Str, y: Str) bool {
        return std.mem.eql(u8, x, y);
    }
}.same;
pub fn remote(io: Io, a: Alloc, env: *const Env, user: Str, service: Str) ![]Message {
    return remoteBox(io, a, env, user, service, "mbox");
}
pub fn remoteBox(io: Io, a: Alloc, env: *const Env, user: Str, service: Str, name: Str) ![]Message {
    return readRemote(io, a, env, user, service, name, .{});
}
fn readRemote(io: Io, a: Alloc, env: *const Env, user: Str, service: Str, name: Str, filter: struct { only: ?usize = null, after: usize = 0, keep: ?Alloc = null }) ![]Message {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ service, name }, 0);
    var listing = Io.Writer.Allocating.init(a);
    const status = try client.run(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "ls", "--", path }, &listing.writer);
    if (status != 0) return error.MailboxUnavailable;
    var ids: std.ArrayList(usize) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listing.written(), '\n');
    while (lines.next()) |s| {
        const id = std.fmt.parseInt(usize, s, 10) catch continue;
        if (id > filter.after and (filter.only == null or filter.only.? == id)) try ids.append(a, id);
    }
    std.mem.sort(usize, ids.items, {}, std.sort.asc(usize));
    var messages: std.ArrayList(Message) = .empty;
    for (ids.items) |id| {
        const msgpath = try std.fmt.allocPrintSentinel(a, "{s}/{d}/rawunix", .{ path, id }, 0);
        var raw = Io.Writer.Allocating.init(a);
        const read_status = try client.run(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "read", "--", msgpath }, &raw.writer);
        if (read_status != 0) return error.MessageUnavailable;
        const bytes = if (filter.keep) |keep| try keep.dupe(u8, raw.written()) else raw.written();
        var message = try Message.parse(filter.keep orelse a, bytes, 0);
        message.remote_id = id;
        try messages.append(a, message);
    }
    return messages.items;
}
// Mailbox numbers can be reused if a service is restarted. Compare
// the selected bytes in the same server session before committing.
pub fn verify(a: Alloc, s: *client.Session, box: Str, m: *const Message) !void {
    const path = try std.fmt.allocPrint(a, "{s}/{d}/rawunix", .{ box, m.remote_id.? });
    defer a.free(path);
    try s.client.walk(path);
    defer _ = s.client.call(.{ .kind = .Tclunk, .fid = s.client.fid }) catch {};
    try s.client.open(0);
    var pos: usize = 0;
    while (true) {
        const bytes = try s.client.read(pos);
        if (bytes.len == 0) break;
        if (!std.mem.startsWith(u8, m.raw[pos..], bytes)) return error.MailboxChanged;
        pos += bytes.len;
    }
    if (pos != m.raw.len) return error.MailboxChanged;
}

fn number(s: *Str) !?usize {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s.*[i])) i += 1;
    if (i == 0) return null;
    const n = try std.fmt.parseInt(usize, s.*[0..i], 10);
    s.* = s.*[i..];
    return n;
}
fn headerFields(a: Alloc, m: *const Message, id: Str, depth: usize, buffer: []u8) !Str {
    // snprintHeader builds typeid in 64 bytes, then writes either a
    // 256-byte H line or a 128-byte inline attachment separator.
    var typebuf: [64]u8 = undefined;
    const full = std.fmt.bufPrint(&typebuf, "{s}    {s}", .{ id, m.mime }) catch &typebuf;
    const desc = utf8Prefix(full, typebuf.len - 1);
    const width: usize = if (depth < 6) 32 else 64;
    const runes = std.unicode.utf8CountCodepoints(desc) catch desc.len;
    var line = Io.Writer.fixed(buffer);
    try line.writeAll(desc);
    try line.splatByteAll(' ', width -| runes);
    try line.print(" {d:<6} ", .{m.raw.len - m.unixheader.len});
    const sender = try Sender.read(a, m);
    for ([_]Str{ "file", "from", "subj" }, [_]Str{ m.filename, sender.from, m.field("subject") }) |key, value| {
        if (value.len > 0) line.print("({s},{s})", .{ key, value }) catch break;
    }
    return utf8Prefix(line.buffered(), buffer.len - 1);
}

fn header(a: Alloc, m: *const Message, id: Str, depth: usize, out: *Io.Writer) anyerror!void {
    var buffer: [256]u8 = undefined;
    try out.writeAll(try headerFields(a, m, id, depth, &buffer));
    try out.writeByte('\n');
    for (m.parts.items, 1..) |*part, i| try header(a, part, try std.fmt.allocPrint(a, "{s}.{d}", .{ id, i }), depth + 1, out);
}
// findctype uses the first matching prefix. In particular, HTML uses
// the first of the two extensions in nedmail's table.
fn extension(m: *const Message) Str {
    const types = [_]struct { Str, Str }{
        .{ "text/plain", "txt" },      .{ "text/html", "htm" },               .{ "text/tab-separated-values", "tsv" },
        .{ "text/richtext", "rtx" },   .{ "text/rtf", "rtf" },                .{ "text", "txt" },
        .{ "message/rfc822", "msg" },  .{ "message/delivery-status", "txt" }, .{ "image/bmp", "bmp" },
        .{ "image/jpeg", "jpg" },      .{ "image/gif", "gif" },               .{ "image/png", "png" },
        .{ "application/pdf", "pdf" }, .{ "application/postscript", "ps" },   .{ "application/", "" },
        .{ "image/", "" },             .{ "multipart/", "mul" },
    };
    for (types) |entry| if (std.mem.startsWith(u8, m.mime, entry[0])) return entry[1];
    return "bin";
}

// The original plumb() caches the first open of "send", including failure.
const Viewer = struct {
    io: Io,
    env: *const Env,
    session: client.Session = undefined,
    sender: ?client.File = null,
    attempted: bool = false,

    fn close(v: *Viewer) void {
        if (v.sender) |file| {
            file.close();
            v.session.close(v.io);
        }
    }

    fn show(v: *Viewer, a: Alloc, m: *const Message, path: Str) !bool {
        // Only a recognized MIME type can choose a port and suffix. Never
        // include an attachment filename or any message body bytes.
        const ext = extension(m);
        const dst: Str = if (eq(ext, "jpg") or eq(ext, "png") or eq(ext, "gif") or eq(ext, "bmp"))
            "image"
        else if (eq(ext, "ps") or eq(ext, "pdf"))
            "postscript"
        else
            return false;
        if (!v.attempted) {
            v.attempted = true;
            v.sender = v.session.nsopen(v.io, a, v.env, "plumb", null, "send", 1) catch return false;
            v.session.client.quiet = true;
        }
        const sender = if (v.sender) |*file| file else return false;
        const msg = plumb.Message{
            .src = "mail",
            .dst = dst,
            .data = try std.fmt.allocPrint(a, "{s}/body.{s}", .{ path, ext }),
        };
        // pcmd reports use of the plumber once the port has opened,
        // even if the plumber subsequently rejects a message.
        _ = plumb.plumbsendtofid(a, sender, msg) catch return true;
        return true;
    }
};

const Part = struct {
    id: Str,
    path: Str,
    reader: *Reader,

    fn child(parent: Part, a: Alloc, i: usize) !Part {
        return .{
            .id = try std.fmt.allocPrint(a, "{s}.{d}", .{ parent.id, i }),
            .reader = parent.reader,
            .path = try std.fmt.allocPrint(a, "{s}/{d}", .{ parent.path, i }),
        };
    }

    fn separator(part: Part, a: Alloc, m: *const Message, out: *Io.Writer, is_inline: bool) !void {
        var buffer: [128]u8 = undefined;
        const line = try headerFields(a, m, part.id, 0, &buffer);
        try out.writeAll(if (is_inline) "\n--- " else "\n!--- ");
        // compress() collapses repeated spaces, including those in filenames.
        var space = true;
        for (line) |c| {
            if (c != ' ' or !space) try out.writeByte(c);
            space = c == ' ';
        }
        try out.print(" {s}/body", .{part.path});
        const ext = extension(m);
        if (ext.len != 0) try out.print(".{s}", .{ext});
        try out.writeAll(if (is_inline) "\n\n" else "\n");
    }

    fn display(part: Part, a: Alloc, m: *const Message, out: *Io.Writer, last: bool) anyerror!void {
        try out.writeAll(m.unixheader);
        if (!m.mime_part and m.header.len > 0) {
            try out.writeAll(try mailbox.words(a, m.header));
            try out.writeByte('\n');
        }
        if (eq(m.mime, "text/html")) {
            try out.writeAll("!htmlfmt\n");
            try @import("htmlfmt.zig").renderUtf8(a, m.body, 40, out);
            return out.writeAll("!\n");
        }
        if (displayable(m)) {
            try out.writeAll(m.body);
            if (last and !std.mem.endsWith(u8, m.body, "\n")) try out.writeByte('\n');
            return;
        }
        const parts = m.parts.items;
        if (eq(m.mime, "message/rfc822") and parts.len != 0)
            return (try part.child(a, 1)).display(a, &parts[0], out, last);
        if (eq(m.mime, "multipart/alternative")) {
            if (alternative(parts)) |i|
                return (try part.child(a, i + 1)).display(a, &parts[i], out, last);
        } else if (std.mem.startsWith(u8, m.mime, "multipart/") and parts.len != 0) {
            for (parts, 1..) |*p, i| {
                const sub = try part.child(a, i);
                if (i > 1) {
                    const is_inline = std.ascii.startsWithIgnoreCase(p.field("content-disposition"), "inline");
                    try sub.separator(a, p, out, is_inline);
                    if (!is_inline) continue;
                }
                try sub.display(a, p, out, last and i == parts.len);
            }
            return;
        } else if (!std.mem.startsWith(u8, m.mime, "multipart/")) {
            if (part.reader.viewer) |v| {
                if (try v.show(a, m, part.path))
                    return out.print("\n!--- using plumber to display message of type {s}\n", .{m.mime});
            }
            return out.print("\n!--- cannot display messages of type {s}\n", .{m.mime});
        }
        try summary(part.reader, out, part.id, m);
        try out.writeByte('\n');
    }
};

fn attachmentName(m: *const Message) !Str {
    const name = if (std.mem.findLastAny(u8, m.filename, "/\\")) |slash| m.filename[slash + 1 ..] else m.filename;
    if (!@import("post9p.zig").validName(name) or std.mem.findAny(u8, name, ":\r\n") != null)
        return error.MissingFilename;
    return name;
}

const Save = struct {
    permanent: Alloc,
    gpa: Alloc,
    user: Str,
    source: Str,
    box: Str,
    service: ?Str,
    env: *const Env,

    fn remoteMailbox(s: Save, io: Io, a: Alloc, target: Str, id: usize) !void {
        if (!@import("post9p.zig").validName(target) or std.mem.findAny(u8, target, "' \t\r\n") != null)
            return error.InvalidFilename;
        const request = try std.fmt.allocPrint(a, "save {s} {d}", .{ target, id });
        try s.control(io, a, request);
    }

    fn control(s: Save, io: Io, a: Alloc, request: Str) !void {
        var session: client.Session = undefined;
        const path = try std.fmt.allocPrint(a, "{s}/ctl", .{s.box});
        const ctl = try session.nsopen(io, a, s.env, s.service.?, null, path, 1);
        defer session.close(io);
        defer ctl.close();
        if (request.len > session.client.unit) return error.CommandTooLong;
        try session.client.write(0, request);
    }

    fn bySender(s: Save, io: Io, a: Alloc, out: *Io.Writer, m: *const Message, root: *const Message) !void {
        const from = try mailbox.addresses(a, m.field("from"), " ");
        var envelope = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
        _ = envelope.next();
        const addr = if (from.len != 0) from else envelope.next() orelse return error.InvalidFilename;
        const receiver = if (std.mem.findLastAny(u8, addr, "!")) |bang| addr[bang + 1 ..] else addr;
        const name = try a.dupe(u8, std.mem.sliceTo(receiver, '@'));
        for (name) |*ch| if (ch.* == '/') {
            ch.* = '_';
        };
        if (!@import("post9p.zig").validName(name) or name[0] == '.' or
            std.mem.findAny(u8, name, ":\r\n\t") != null or std.mem.endsWith(u8, name, " ") or std.mem.endsWith(u8, name, "."))
            return error.InvalidFilename;

        const base = std.fs.path.dirname(s.source) orelse ".";
        const dir = try Io.Dir.cwd().openDir(io, base, .{ .follow_symlinks = false });
        defer dir.close(io);
        const sub: ?Io.Dir = dir.openDir(io, "f", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
        defer if (sub) |folder| folder.close(io);
        if (sub == null) {
            for ([_]Str{ "pipeto", "pipefrom", "L.mbox", "forward", "names", std.fs.path.basename(s.source) }) |reserved| {
                if (std.ascii.eqlIgnoreCase(name, reserved)) {
                    std.debug.print("!won't overwrite {s}\n", .{name});
                    return error.ReservedMailbox;
                }
            }
        }
        const dest = sub orelse dir;
        const info: ?Io.File.Stat = dest.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (info) |stat| if (stat.kind != .file or stat.nlink != 1) return error.PathAlreadyExists;
        try appendMessage(io, a, dest, name, info, true, m, root);
        const path = if (sub != null) try std.fs.path.join(a, &.{ base, "f", name }) else try std.fs.path.join(a, &.{ base, name });
        try out.print("!saved in {s}\n", .{path});
    }

    fn appendMessage(io: Io, a: Alloc, dir: Io.Dir, path: Str, info: ?Io.File.Stat, by_sender: bool, m: *const Message, root: *const Message) !void {
        const dest = if (info == null)
            try dir.createFile(io, path, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) })
        else
            try dir.openFile(io, path, .{ .mode = if (by_sender) .read_write else .write_only, .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true });
        defer dest.close(io);
        const stat = try dest.stat(io);
        if (by_sender and (stat.kind != .file or stat.nlink != 1)) return error.InvalidMailbox;
        const size = stat.size;
        if (by_sender and size != 0) {
            var prefix: [5]u8 = undefined;
            if (try dest.readPositionalAll(io, &prefix, 0) != prefix.len or !eq(&prefix, "From ")) return error.InvalidMailbox;
        }
        try io.vtable.fileSeekTo(io.userdata, dest, size);
        // appendtofile takes the envelope from the enclosing letter,
        // even when the selected part has no unixheader of its own.
        var raw = Io.Reader.fixed(m.raw[m.unixheader.len..]);
        var writer = dest.writerStreaming(io, &.{});
        try writer.interface.writeAll(root.unixheader);
        _ = try @import("upasdeliver.zig").append(&raw, &writer.interface, try a.alloc(u8, 64 * 1024));
    }

    fn store(s: Save, io: Io, a: Alloc, out: *Io.Writer, m: *const Message, root: *const Message, mbox: bool, arg: Str) !void {
        const cwd = Io.Dir.cwd();
        const name = if (arg.len != 0) arg else if (mbox) "stored" else try attachmentName(m);
        const explicit = std.fs.path.isAbsolute(name) or std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../");
        if (mbox and !explicit) {
            if (root != m) return error.InvalidMessage;
            if (s.service != null) return s.remoteMailbox(io, a, name, m.remote_id orelse return error.InvalidMessage);
            return @import("mailfs.zig").saveMessage(io, a, s.source, name, m);
        }
        var path = if (explicit) name else try std.fs.path.join(a, &.{ std.fs.path.dirname(s.source) orelse ".", name });
        var inferred = arg.len == 0 and !mbox;
        var existing: ?Io.File.Stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing != null and existing.?.kind == .directory and !inferred) {
            path = try std.fs.path.join(a, &.{ path, try attachmentName(m) });
            inferred = true;
            existing = null;
        }
        if (existing) |stat| {
            if (inferred or stat.kind != .file or stat.nlink != 1) return error.PathAlreadyExists;
        }
        if (mbox) {
            try appendMessage(io, a, cwd, path, existing, false, m, root);
        } else {
            const perms: Io.File.Permissions = if (existing) |stat| stat.permissions else if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600);
            // w replaces an explicitly chosen file. A MIME-supplied name
            // may only create a new file and never follows a symlink.
            var dest = try cwd.createFileAtomic(io, path, .{ .replace = existing != null, .permissions = perms });
            defer dest.deinit(io);
            try dest.file.writeStreamingAll(io, m.body);
            if (existing != null) try dest.replace(io) else try dest.link(io);
        }
        try out.print("!saved in {s}\n", .{path});
    }
};

const Sender = struct {
    from: Str,
    date: Str,

    fn read(a: Alloc, m: *const Message) !Sender {
        var words = std.mem.tokenizeAny(u8, m.unixheader, " \t\n\r");
        _ = words.next();
        const fallback = words.next() orelse "";
        const addresses = try mailbox.addresses(a, m.field("from"), " ");
        return .{
            .from = if (addresses.len == 0) fallback else addresses,
            .date = if (m.unixheader.len == 0) m.field("date") else std.mem.trim(u8, words.rest(), " \t\r\n"),
        };
    }
};

fn dateField(io: Io, zone: ?Str, now: i64, date: Str, buf: *[96]u8) !Str {
    const calendar = @import("calendar.zig");
    var it = std.mem.tokenizeAny(u8, date[0..@min(63, date.len)], " \t\r\n");
    var f: [6]Str = undefined;
    for (&f) |*field| field.* = it.next() orelse {
        // cracktime limits an unrecognized date to a 16-byte buffer.
        const n = try snprint(buf[0..16], "%10.10s", &.{.{ .str = date }});
        return buf[0..n];
    };
    const rfc = std.mem.findScalar(u8, f[0], ',') != null and std.mem.findScalar(u8, f[4], ':') != null;
    if (!rfc and std.mem.findScalar(u8, f[3], ':') == null) {
        const local = calendar.localtime(io, zone, now);
        return std.fmt.bufPrint(buf, "{d:>2}/{d:0>2} ", .{ @abs(local.mon), @abs(local.mday) });
    }
    const month = f[if (rfc) 2 else 1];
    var tm = calendar.Tm{
        .mon = 1,
        .mday = std.fmt.parseInt(i32, f[if (rfc) 1 else 2], 10) catch 0,
        .year = @as(i64, std.fmt.parseInt(i32, f[if (rfc) 3 else 5], 10) catch 0) - 1900,
        .zone = @splat(0),
    };
    // cracktime deliberately feeds its one-based month to tm2sec.
    for (calendar.months, 1..) |name, index| {
        if (std.ascii.eqlIgnoreCase(month, name[0..3])) {
            tm.mon = @intCast(index);
            break;
        }
    }
    const then = try calendar.tm2sec(io, zone, tm);
    if (now - then >= 365 * 86400 / 2)
        return std.fmt.bufPrint(buf, "{d:>2}/{d:0>2}  {d:>4}", .{ @abs(tm.mon), @abs(tm.mday), @abs(tm.year + 1900) });
    const time = f[if (rfc) 4 else 3];
    const minutes = std.mem.findScalar(u8, time, ':').? + 1;
    const end = std.mem.findScalarPos(u8, time, minutes, ':') orelse time.len;
    return std.fmt.bufPrint(buf, "{d:>2}/{d:0>2} {s}", .{ @abs(tm.mon), @abs(tm.mday), time[0..end] });
}

fn utf8Prefix(text: Str, limit: usize) Str {
    var end = @min(text.len, limit);
    while (end != 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn summary(r: *Reader, out: *Io.Writer, label: Str, m: *const Message) !void {
    const sender = try Sender.read(r.a, m);
    const size = m.raw.len - m.unixheader.len;
    // Both hcmd and summary searches use the same 256-byte C buffer.
    var buf: [256]u8 = undefined;
    if (sender.from.len == 0) {
        const n = try snprint(&buf, "%-3s    %s %6d  %s", &.{
            .{ .str = label }, .{ .str = m.mime }, .{ .uint = size }, .{ .str = m.filename },
        });
        return out.writeAll(buf[0..n]);
    }
    var date_buf: [96]u8 = undefined;
    const zone = if (r.save) |s| s.env.get("timezone") else null;
    const date = try dateField(r.io, zone, Io.Timestamp.now(r.io, .real).toSeconds(), sender.date, &date_buf);
    var n = try snprint(&buf, "%-3s %c%c%c %6d  %11.11s ", &.{
        .{ .str = label },
        .{ .int = if (m.parts.items.len > 0) 'H' else ' ' },
        .{ .int = if (r.deleted.contains(m.raw.ptr)) 'd' else ' ' },
        .{ .int = if (r.stored.contains(m)) 's' else ' ' },
        .{ .uint = size },
        .{ .str = date },
    });
    const subject = m.field("subject");
    if (subject.len == 0) {
        n += try snprint(buf[n..], "%s", &.{.{ .str = sender.from }});
    } else {
        // dir2message measures top-level addresses in bytes. The fmt
        // field width and precision both count runes, including on parts.
        const width = try r.senderWidth();
        const trimmed = std.mem.trimStart(u8, subject, " ");
        n += try snprint(buf[n..], "%-*.*s %s", &.{
            .{ .uint = width }, .{ .uint = width }, .{ .str = sender.from }, .{ .str = trimmed[0..@min(trimmed.len, 50)] },
        });
    }
    try out.writeAll(buf[0..n]);
}

fn displayable(m: *const Message) bool {
    return std.mem.startsWith(u8, m.mime, "text/") or eq(m.mime, "text") or eq(m.mime, "message/delivery-status");
}
fn alternative(parts: []const Message) ?usize {
    for (parts, 0..) |*p, i| if (eq(extension(p), "txt")) return i;
    for (parts, 0..) |*p, i| if (displayable(p)) return i;
    return null;
}

fn quoted(a: Alloc, out: *Io.Writer, m: *const Message) anyerror!void {
    try out.writeByte('\n');
    const sender = try Sender.read(a, m);
    if (sender.from.len > 0) try out.print("On {s}, {s} wrote:\n", .{ sender.date, sender.from });
    if (displayable(m)) {
        // printpartindented uses Brdline: an incomplete line stops
        // quoting, and %s stops at an embedded NUL. upas/fs includes
        // the MIME separator newline before transfer decoding.
        const encoding = m.field("content-transfer-encoding");
        const limit = @import("bio.zig").buffer_size;
        const boundary = m.boundary_newline and !std.ascii.eqlIgnoreCase(encoding, "base64");
        const qp = std.ascii.eqlIgnoreCase(encoding, "quoted-printable");
        const final_lf = boundary or (qp and !std.mem.endsWith(u8, m.body, "\n"));
        var body = m.body;
        while (true) {
            const chunk = body[0..@min(body.len, limit)];
            const end = std.mem.findScalar(u8, chunk, '\n') orelse {
                if (final_lf and body.len < limit)
                    try out.print("> {s}\n", .{std.mem.sliceTo(body, 0)});
                break;
            };
            try out.print("> {s}\n", .{std.mem.sliceTo(body[0..end], 0)});
            body = body[end + 1 ..];
        }
        try out.writeByte('\n');
    } else if (eq(m.mime, "multipart/alternative")) {
        if (alternative(m.parts.items)) |i| try quoted(a, out, &m.parts.items[i]);
    } else if (std.mem.startsWith(u8, m.mime, "multipart/") and m.parts.items.len != 0) {
        try quoted(a, out, &m.parts.items[0]);
    }
}
// Every MIME level numbers its own children starting at one. The path
// lives across commands, beyond the per-command scratch allocator.
const Location = struct {
    parents: [32]usize = undefined,
    depth: usize = 0,
    items: []const Message,
    id: usize = 0,
    // Positions and parent links stay dense so +/- and ranges follow live
    // siblings. Only the top-level address and display use upas/fs IDs.
    natural: []const Message = &.{},

    fn visible(loc: *const Location, position: usize, depth: usize) usize {
        if (depth != 0 or loc.natural.len == 0 or position == 0) return position;
        return loc.natural[position - 1].remote_id orelse position;
    }
    fn positionOf(loc: *const Location, n: usize) !usize {
        if (loc.depth != 0 or loc.natural.len == 0 or n == 0) return n;
        for (loc.natural, 1..) |m, i| if ((m.remote_id orelse i) == n) return i;
        return error.Address;
    }
    fn descend(loc: *Location) !void {
        if (loc.id == 0 or loc.id > loc.items.len or loc.depth == loc.parents.len) return error.NoParts;
        const parts = loc.items[loc.id - 1].parts.items;
        if (parts.len == 0) return error.NoParts;
        loc.parents[loc.depth] = loc.id;
        loc.depth += 1;
        loc.items = parts;
        loc.id = 1;
    }
    fn advance(loc: *Location, root: []const Message) !void {
        while (loc.id >= loc.items.len) {
            if (loc.depth == 0) return error.Address;
            loc.depth -= 1;
            loc.id = loc.parents[loc.depth];
            loc.items = root;
            for (loc.parents[0..loc.depth]) |parent| loc.items = loc.items[parent - 1].parts.items;
        }
        loc.id += 1;
    }
    fn write(loc: *const Location, out: *Io.Writer) !void {
        for (loc.parents[0..loc.depth], 0..) |parent, depth| try out.print("{d}.", .{loc.visible(parent, depth)});
        try out.print("{d}", .{loc.visible(loc.id, loc.depth)});
    }
    fn label(loc: *const Location, a: Alloc) !Str {
        var buf = Io.Writer.Allocating.init(a);
        try loc.write(&buf.writer);
        return buf.written();
    }
};
const Reader = struct {
    io: Io,
    a: Alloc,
    out: *Io.Writer,
    messages: []const Message,
    reverse: bool = false,
    natural: bool = false,
    grown: []Message = &.{},
    singleton: bool = false,
    longest_from: usize = 0,
    // Raw bytes stay in the reader arena when root records move on refresh.
    deleted: std.AutoHashMapUnmanaged([*]const u8, void) = .empty,
    box: Str = "mbox",
    viewer: ?*Viewer = null,
    save: ?Save = null,
    stored: std.AutoHashMapUnmanaged(*const Message, void) = .empty,
    cur: Location,
    last_pattern: [255]u8 = undefined,
    pattern_len: usize = 0,

    const Search = struct {
        re: @import("regexp.zig").Regex,
        delimiter: u8,
        fn matches(search: *const Search, r: *Reader, loc: *const Location) !bool {
            const m = &loc.items[loc.id - 1];
            if (search.delimiter == '%') {
                // rawsearch runs regexec independently on NUL-terminated
                // 4096-byte reads, seeking back 128 bytes after full reads.
                var raw = m.raw[m.unixheader.len..];
                while (raw.len != 0) {
                    const block = raw[0..@min(raw.len, 4096)];
                    if (try search.re.find(std.mem.sliceTo(block, 0), 0) != null) return true;
                    if (block.len < 4096) break;
                    raw = raw[4096 - 128 ..];
                }
                return false;
            }
            var line = Io.Writer.Allocating.init(r.a);
            defer line.deinit();
            const label = try loc.label(r.a);
            defer r.a.free(label);
            try summary(r, &line.writer, label, m);
            return try search.re.find(line.written(), 0) != null;
        }
    };

    fn compile(r: *Reader, s: *Str) !Search {
        const delimiter = s.*[0];
        s.* = s.*[1..];
        const end = std.mem.findScalar(u8, s.*, delimiter) orelse s.len;
        var pattern = s.*[0..end];
        s.* = s.*[@min(end + 1, s.len)..];
        if (pattern.len == 0) {
            pattern = r.last_pattern[0..r.pattern_len];
        } else {
            r.pattern_len = @min(pattern.len, r.last_pattern.len);
            @memcpy(r.last_pattern[0..r.pattern_len], pattern[0..r.pattern_len]);
        }
        return .{ .re = try @import("regexp.zig").compile(r.a, pattern, .{}), .delimiter = delimiter };
    }

    fn address(r: *Reader, s: *Str, loc: *Location, nested: bool) !void {
        var last = loc.items.len;
        var id = loc.id;
        while (true) {
            // parseaddr consumes a sign before deciding which kind of
            // address follows. Only counts and bare signs move by siblings.
            const sign: ?u8 = if (s.len != 0 and (s.*[0] == '+' or s.*[0] == '-')) s.*[0] else null;
            if (sign != null) s.* = s.*[1..];
            if (s.len != 0 and std.mem.findScalar(u8, "/%?", s.*[0]) != null) {
                var search = try r.compile(s);
                defer search.re.deinit();
                while (true) {
                    if (search.delimiter == '?') {
                        if (id <= 1) return error.Search;
                        id -= 1;
                    } else {
                        if (id >= last) return error.Search;
                        id += 1;
                    }
                    loc.id = id;
                    if (try search.matches(r, loc)) break;
                }
            } else if (s.len != 0 and (s.*[0] == ',' or s.*[0] == '$')) {
                // parseaddr resolves these against first, even when a
                // signed address started from a nested current message.
                if (!nested) {
                    loc.* = .{ .items = r.messages, .natural = r.cur.natural };
                    last = r.messages.len;
                }
                if (s.*[0] == '$') {
                    id = last;
                    s.* = s.*[1..];
                } else id = @min(1, last);
            } else if (s.len != 0 and s.*[0] == '.') {
                s.* = s.*[1..];
            } else if (sign) |direction| {
                const n = try number(s) orelse 1;
                if (direction == '+') {
                    if (n > last - id) return error.Address;
                    id += n;
                } else {
                    if (n != 0 and n >= id) return error.Address;
                    id -= n;
                }
            } else {
                if (try number(s)) |n| id = try loc.positionOf(n);
            }
            if (id > last) return error.Address;
            if (s.len == 0 or std.mem.findScalar(u8, "+-/%", s.*[0]) == null) break;
        }
        // An unsigned zero names &top at every MIME level. Resolve
        // chained sibling offsets before returning to the root list.
        if (id == 0) loc.* = .{ .items = r.messages, .natural = r.cur.natural } else loc.id = id;
    }
    fn select(r: *Reader, s: *Str) !Location {
        const absolute = s.len != 0 and std.ascii.isDigit(s.*[0]);
        var loc = if (absolute) Location{ .items = r.messages, .natural = r.cur.natural } else r.cur;
        try r.address(s, &loc, false);
        while (s.len > 0 and s.*[0] == '.') {
            s.* = s.*[1..];
            if (loc.id == 0) {
                if (r.messages.len == 0) return error.NoParts;
                loc.id = 1;
            } else try loc.descend();
            try r.address(s, &loc, true);
        }
        return loc;
    }
    fn messagePath(r: *Reader, loc: *const Location) !Str {
        // The visible IDs may be reversed or renumbered. Paths always
        // refer to the original upas/fs directory number.
        const root = if (loc.depth == 0) loc.id else loc.parents[0];
        const number_on_disk = r.messages[root - 1].remote_id orelse if (r.reverse) r.messages.len - root + 1 else root;
        var path = Io.Writer.Allocating.init(r.a);
        try path.writer.print("{s}/{d}", .{ r.box, number_on_disk });
        if (loc.depth != 0) {
            for (loc.parents[1..loc.depth]) |parent| try path.writer.print("/{d}", .{parent});
            try path.writer.print("/{d}", .{loc.id});
        }
        return path.written();
    }

    fn print(r: *Reader, loc: *const Location, label: Str, finish_line: bool) !void {
        const part = Part{ .id = label, .path = try r.messagePath(loc), .reader = r };
        try part.display(r.a, &loc.items[loc.id - 1], r.out, finish_line);
    }

    fn senderWidth(r: *Reader) !usize {
        if (r.longest_from == 0) {
            var width: usize = 12;
            for (r.messages) |*msg| {
                const addr = try Sender.read(r.a, msg);
                width = @max(width, addr.from.len);
            }
            r.longest_from = width;
        }
        return r.longest_from;
    }

    fn incorporate(r: *Reader, loc: Location) !void {
        r.cur = loc;
        const save = r.save orelse return;
        const old = r.messages;
        const added = if (save.service) |service| blk: {
            save.control(r.io, r.a, "refresh") catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => {}, // Like icmd, still read the directory.
            };
            var highest: usize = 0;
            for (old) |m| highest = @max(highest, m.remote_id orelse 0);
            break :blk try readRemote(r.io, r.a, save.env, save.user, service, save.box, .{ .after = highest, .keep = save.permanent });
        } else blk: {
            // Local mailboxes have no persistent ID. Only incorporate an
            // appended suffix after verifying every original message.
            if (eq(save.source, "-")) return;
            const cwd = Io.Dir.cwd();
            const stat = cwd.statFile(r.io, save.source, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.MailboxChanged,
                else => return err,
            };
            if (stat.kind != .file) return;
            var data: Str = try cwd.readFileAlloc(r.io, save.source, r.a, .unlimited);
            for (0..old.len) |i| {
                const bytes = old[if (r.reverse) old.len - 1 - i else i].raw;
                if (!std.mem.startsWith(u8, data, bytes)) return error.MailboxChanged;
                data = data[bytes.len..];
            }
            if (data.len == 0) return;
            if (!std.mem.startsWith(u8, data, "From ")) return error.MailboxChanged;
            break :blk try mailbox.mbox(save.permanent, try save.permanent.dupe(u8, data));
        };
        r.longest_from = 0;
        if (added.len == 0) return;
        if (r.reverse) std.mem.reverse(Message, added);
        const shift = if (r.reverse) added.len else 0;
        const next = try save.gpa.alloc(Message, old.len + added.len);
        errdefer save.gpa.free(next);
        @memcpy(next[shift..][0..old.len], old);
        @memcpy(next[if (r.reverse) 0 else old.len..][0..added.len], added);
        // Only root message records move. MIME children retain their
        // original allocations and the selected child remains current.
        for (old, 0..) |*m, i| {
            if (r.stored.remove(m)) try r.stored.put(save.permanent, &next[i + shift], {});
        }
        try r.out.print("{d} new message{s}\n", .{ added.len, if (added.len == 1) "" else "s" });
        if (loc.depth == 0) {
            r.cur.items = next;
            if (loc.id != 0) r.cur.id += shift;
        } else r.cur.parents[0] += shift;
        if (r.natural) r.cur.natural = next;
        save.gpa.free(r.grown);
        r.grown = next;
        r.messages = next;
    }

    fn writeDeletion(r: *Reader, save: Save) !void {
        var data = Io.Writer.Allocating.init(r.a);
        if (save.service) |service| {
            // Verify every ID in this session, then issue a single ctl
            // request. Never commit just the first part of a deletion list.
            var session: client.Session = undefined;
            try session.nsmount(r.io, r.a, save.env, service, null);
            defer session.close(r.io);
            try data.writer.writeAll("delete ");
            try @import("flags.zig").quote(&data.writer, save.box);
            for (r.messages) |*m| {
                if (!r.deleted.contains(m.raw.ptr)) continue;
                try verify(r.a, &session, save.box, m);
                try data.writer.print(" {d}", .{m.remote_id.?});
            }
            try session.client.walk(try std.fmt.allocPrint(r.a, "{s}/ctl", .{save.box}));
            try session.client.open(1);
            if (data.written().len > session.client.unit) return error.CommandTooLong;
            try session.client.write(0, data.written());
        } else {
            if (eq(save.source, "-")) return error.InvalidMailbox;
            var expected = Io.Writer.Allocating.init(r.a);
            for (0..r.messages.len) |i| {
                const m = &r.messages[if (r.reverse) r.messages.len - 1 - i else i];
                if (m.unixheader.len == 0) return error.InvalidMailbox;
                try expected.writer.writeAll(m.raw);
                if (!r.deleted.contains(m.raw.ptr)) try data.writer.writeAll(m.raw);
            }
            try @import("mailfs.zig").replaceMailbox(r.io, save.source, expected.written(), data.written());
        }
    }

    fn flushDeleted(r: *Reader) !void {
        const count = r.deleted.count();
        if (count == 0) return;
        const save = r.save orelse return error.InvalidMailbox;
        const old = r.messages;
        // flushdeleted renumbers messages without recomputing longestfrom.
        _ = try r.senderWidth();
        const next = try save.gpa.alloc(Message, old.len - count);
        var cur = r.cur;
        const selected = if (cur.depth == 0) cur.id else cur.parents[0];
        var kept: usize = 0;
        for (old, 1..) |*m, i| {
            const marked = r.deleted.contains(m.raw.ptr);
            if (selected == i) {
                if (marked) cur.depth = 0;
                if (cur.depth == 0) cur.id = kept + 1 else cur.parents[0] = kept + 1;
            }
            if (!marked) {
                next[kept] = m.*;
                kept += 1;
            }
        }
        if (cur.depth == 0) {
            cur.items = next;
            if (cur.id > kept) cur.id = @min(1, kept);
        }
        if (r.natural) cur.natural = next;
        r.writeDeletion(save) catch |err| {
            save.gpa.free(next);
            return err;
        };
        kept = 0;
        for (old) |*m| {
            const stored = r.stored.remove(m);
            if (r.deleted.contains(m.raw.ptr)) continue;
            if (stored) r.stored.putAssumeCapacity(&next[kept], {});
            kept += 1;
        }
        r.deleted.clearRetainingCapacity();
        save.gpa.free(r.grown);
        r.grown = next;
        r.messages = next;
        r.cur = cur;
        try r.out.print("!{d} message{s} deleted\n", .{ count, if (count == 1) "" else "s" });
    }

    fn browse(r: *Reader, start: Location) !void {
        // bcmd starts a fresh ten-header window at each selected message.
        var loc = start;
        loc.id = @max(1, loc.id);
        const last = @min(loc.items.len, loc.id +| 9);
        while (loc.id <= last) : (loc.id += 1) {
            const m = &loc.items[loc.id - 1];
            try summary(r, r.out, try loc.label(r.a), m);
            try r.out.writeByte('\n');
            r.cur = loc;
        }
    }

    fn mark(r: *Reader, root: usize) !void {
        const save = r.save orelse return error.InvalidMailbox;
        const raw = r.messages[root - 1].raw;
        if (raw.len == 0) return error.InvalidMailbox;
        try r.deleted.put(save.permanent, raw.ptr, {});
    }

    // tokenize822 retains quotes around local parts containing spaces.
    // Never allow an address supplied by a message to become a mailer flag.
    fn addRecipients(a: Alloc, argv: *std.ArrayList(Str), list: Str) !void {
        var quoted_addr = false;
        var start: usize = 0;
        for (0..list.len + 1) |i| {
            if (i < list.len) {
                if (list[i] == '"') quoted_addr = !quoted_addr;
                if (quoted_addr or (list[i] != ' ' and list[i] != '\t')) continue;
            }
            if (i > start) {
                if (list[start] == '-') return error.BadRecipient;
                try argv.append(a, list[start..i]);
            }
            start = i + 1;
        }
    }

    fn compose(r: *Reader, loc: *const Location, cmd: Str, args: Str) !void {
        const save = r.save orelse return error.DeliveryUnavailable;
        const forward = cmd[0] == 'm' or cmd[0] == 'M';
        const reply = cmd[0] == 'r' or cmd[0] == 'R';
        if (forward and args.len == 0) {
            std.debug.print("!usage: M list-of addresses\n", .{});
            return error.MailFailed;
        }
        const m = &loc.items[loc.id - 1];
        var ancestry: [32]*const Message = undefined;
        var current = m;
        var items: []const Message = r.messages;
        for (loc.parents[0..loc.depth], 0..) |id, i| {
            ancestry[i] = &items[id - 1];
            items = ancestry[i].parts.items;
        }
        var subject = m.field("subject");
        var reply_addr: Str = "";
        if (reply) {
            // A MIME child can inherit its subject and reply address
            // independently from the nearest enclosing messages.
            var depth = loc.depth;
            while (true) {
                if (subject.len == 0) subject = current.field("subject");
                if (reply_addr.len == 0) {
                    for ([_]Str{ "reply-to", "from", "sender" }) |field| {
                        reply_addr = try mailbox.addresses(r.a, current.field(field), " ");
                        if (reply_addr.len != 0) break;
                    }
                    if (reply_addr.len == 0) reply_addr = (try Sender.read(r.a, current)).from;
                }
                if (depth == 0 or (subject.len != 0 and reply_addr.len != 0)) break;
                depth -= 1;
                current = ancestry[depth];
            }
            if (reply_addr.len == 0) return error.NoReplyAddress;
        }

        // Like Acme Mail, require an explicitly configured transport.
        const program = save.env.get("PLAN9_MAIL_MARSHAL") orelse return error.DeliveryUnavailable;
        if (!std.fs.path.isAbsolute(program)) return error.DeliveryUnavailable;
        var argv: std.ArrayList(Str) = .empty;
        try argv.append(r.a, program);
        const path = try r.messagePath(loc);
        if (!forward and subject.len != 0) {
            if (!std.ascii.startsWithIgnoreCase(subject, "re:")) subject = try std.mem.concat(r.a, u8, &.{ "Re: ", subject });
            try argv.appendSlice(r.a, &.{ "-s", subject });
        }
        const filing = cmd.len == 2;
        if (reply) {
            try argv.appendSlice(r.a, &.{ "-R", path });
            if (filing) try argv.append(r.a, "-F");
        }
        if (forward or std.ascii.isUpper(cmd[0])) {
            const mime = if (forward and loc.depth != 0) "mime" else "message/rfc822";
            try argv.appendSlice(r.a, &.{ "-t", mime, "-A", try std.mem.concat(r.a, u8, &.{ path, "/raw" }) });
            if (cmd[0] == 'm') try argv.append(r.a, "-n");
        }
        var extra = std.mem.tokenizeAny(u8, args, " \t\r\n");
        while (extra.next()) |word| try argv.append(r.a, word);
        if (reply) {
            try addRecipients(r.a, &argv, reply_addr);
        } else if (!forward) {
            try addRecipients(r.a, &argv, (try Sender.read(r.a, m)).from);
            for ([_]Str{ "to", "cc" }) |field| try addRecipients(r.a, &argv, try mailbox.addresses(r.a, m.field(field), " "));
        }
        for (argv.items) |word| if (std.mem.findAny(u8, word, "\x00\r\n") != null) return error.BadRecipient;
        if (filing) {
            save.bySender(r.io, r.a, r.out, m, if (loc.depth == 0) m else ancestry[0]) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory or err == error.WriteFailed) return err;
                if (err != error.ReservedMailbox) std.debug.print("!can't file message\n", .{});
                return error.MailFailed;
            };
            try r.stored.put(save.permanent, m, {});
        }
        try r.out.print("!{s}", .{program});
        for (argv.items[1..]) |word| {
            if (std.mem.findScalar(u8, word, ' ') != null) try r.out.print(" '{s}'", .{word}) else try r.out.print(" {s}", .{word});
        }
        try r.out.writeByte('\n');
        try r.out.flush();
        var child = std.process.spawn(r.io, .{ .argv = argv.items, .environ_map = save.env }) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            std.debug.print("couldn't exec {s}\n", .{program});
            return error.MailFailed;
        };
        defer child.kill(r.io);
        if (!(try child.wait(r.io)).success()) {
            std.debug.print("mailer failed\n", .{});
            return error.MailFailed;
        }
        try r.out.writeAll("!\n");
    }

    const raw_pipe = 1;

    fn shell(r: *Reader, args: Str, input: ?Str) !void {
        const save = r.save orelse return error.IllegalCommand;
        const exe = if (@import("builtin").os.tag == .windows) "rc.exe" else "rc";
        const root = save.env.get("PLAN9") orelse "";
        const program = if (std.fs.path.isAbsolute(root))
            try std.fs.path.join(r.a, &.{ root, "bin", exe })
        else blk: {
            const bin = try std.process.executableDirPathAlloc(r.io, r.a);
            const dir = if (eq(std.fs.path.basename(bin), "upas")) std.fs.path.dirname(bin) orelse bin else bin;
            break :blk try std.fs.path.join(r.a, &.{ dir, exe });
        };
        // bangcmd and xpipecmd rejoin the command arguments with a
        // trailing space. Only reader input enters rc's command string.
        var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
        var cmd = Io.Writer.Allocating.init(r.a);
        while (words.next()) |word| {
            try cmd.writer.writeAll(word);
            try cmd.writer.writeByte(' ');
        }
        try r.out.flush();
        var child = std.process.spawn(r.io, .{
            .argv = &.{ program, "-c", cmd.written() },
            .environ_map = save.env,
            .stdin = if (input == null) .inherit else .pipe,
        }) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            std.debug.print("!couldn't exec {s}\n", .{program});
            return r.out.writeAll("!\n");
        };
        defer child.kill(r.io);
        if (input) |bytes| {
            const pipe = child.stdin.?;
            defer pipe.close(r.io);
            child.stdin = null;
            pipe.writeStreamingAll(r.io, bytes) catch |err| switch (err) {
                error.BrokenPipe => {}, // A command can exit before consuming the body.
                else => return err,
            };
        }
        _ = try child.wait(r.io);
        try r.out.writeAll("!\n");
    }

    const help_op = 0;

    // Keep the help text in dispatch order, as in nedmail's cmdtab.
    const Command = struct { name: Str, args: bool, description: Str };
    const commands = [_]Command{
        .{ .name = "a", .args = true, .description = "a        reply to sender and recipients" },
        .{ .name = "A", .args = true, .description = "A        reply to sender and recipients with copy" },
        .{ .name = "b", .args = false, .description = "b        print the next 10 headers" },
        .{ .name = "d", .args = false, .description = "d        mark for deletion" },
        .{ .name = "f", .args = false, .description = "f        file message by from address" },
        .{ .name = "h", .args = false, .description = "h        print elided message summary (,h for all)" },
        .{ .name = "help", .args = false, .description = "help     print this info" },
        .{ .name = "H", .args = false, .description = "H        print message's MIME structure " },
        .{ .name = "i", .args = false, .description = "i        incorporate new mail" },
        .{ .name = "m", .args = true, .description = "m addr   forward mail" },
        .{ .name = "M", .args = true, .description = "M addr   forward mail with message" },
        .{ .name = "p", .args = false, .description = "p        print the processed message" },
        .{ .name = "P", .args = false, .description = "P        print the raw message" },
        .{ .name = "\"", .args = false, .description = "\"        print a quoted version of msg" },
        .{ .name = "q", .args = false, .description = "q        exit and remove all deleted mail" },
        .{ .name = "r", .args = true, .description = "r [addr] reply to sender plus any addrs specified" },
        .{ .name = "rf", .args = true, .description = "rf [addr]file message and reply" },
        .{ .name = "R", .args = true, .description = "R [addr] reply including copy of message" },
        .{ .name = "Rf", .args = true, .description = "Rf [addr]file message and reply with copy" },
        .{ .name = "s", .args = true, .description = "s file   append raw message to file" },
        .{ .name = "u", .args = false, .description = "u        remove deletion mark" },
        .{ .name = "w", .args = true, .description = "w file   store message contents as file" },
        .{ .name = "x", .args = false, .description = "x        exit without flushing deleted messages" },
        .{ .name = "y", .args = false, .description = "y        synchronize with mail box" },
        .{ .name = "=", .args = true, .description = "=        print current message number" },
        .{ .name = "|", .args = true, .description = "|cmd     pipe message body to a command" },
        .{ .name = "||", .args = true, .description = "||cmd     pipe raw message to a command" },
        .{ .name = "!", .args = true, .description = "!cmd     run a command" },
    };

    fn help(r: *Reader, loc: Location) !void {
        try r.out.writeAll(
            \\Commands are of the form [<range>] <command> [args]
            \\<range> := <addr> | <addr>','<addr>| 'g'<search>
            \\<addr> := '.' | '$' | '^' | <number> | <search> | <addr>'+'<addr> | <addr>'-'<addr>
            \\<search> := '/'<regexp>'/' | '?'<regexp>'?' | '%'<regexp>'%'
            \\<command> :=
            \\
        );
        for (commands) |item| try r.out.print("{s}\n", .{item.description});
        r.cur = loc;
    }

    // The C dispatcher calls the command on &top for address zero and
    // empty global selections. Header commands leave the current dot alone.
    fn atTop(r: *Reader, op: u8, args: Str) !bool {
        const top = Location{ .items = r.messages, .natural = r.cur.natural };
        switch (op) {
            help_op => try r.help(top),
            'x' => return false,
            'q' => {
                try r.flushDeleted();
                return false;
            },
            '=' => try r.out.writeAll("0\n"),
            'h', 'H', 'u' => {},
            'b' => try r.browse(top),
            'i', 'y' => try r.incorporate(top),
            'p', 'P', '"' => r.cur = top,
            '!' => {
                try r.shell(args, null);
                r.cur = top;
            },
            '|', raw_pipe, 'a', 'A', 'm', 'M', 'r', 'R' => return error.Address,
            'w', 's', 'f', 'd' => return error.Address,
            else => return error.IllegalCommand,
        }
        if (op == 'y') try r.flushDeleted();
        return true;
    }

    fn command(r: *Reader, input: Str) !bool {
        var s = std.mem.trim(u8, input, " \t\r");
        const global = s.len != 0 and s[0] == 'g';
        var search: ?Search = null;
        defer if (search) |*re| re.re.deinit();
        if (global) {
            s = s[1..];
            if (s.len != 0 and (s[0] == '/' or s[0] == '%')) search = try r.compile(&s);
        }
        const blank = !global and s.len == 0;
        var loc = if (global) Location{ .items = r.messages, .id = 1, .natural = r.cur.natural } else if (s.len == 0) r.cur else try r.select(&s);
        if (blank) try loc.advance(r.messages);
        const last = loc.items.len;
        var from = loc.id;
        var to = if (global) last else from;
        if (!global and s.len != 0 and s[0] == ',') {
            if (from == 0) from = 1;
            s = s[1..];
            const finish = if (s.len == 0 or std.mem.findScalar(u8, "0123456789.$+-/%?,", s[0]) == null) last else blk: {
                const endpoint = try r.select(&s);
                if (!std.mem.eql(usize, loc.parents[0..loc.depth], endpoint.parents[0..endpoint.depth])) return error.NullRange;
                break :blk endpoint.id;
            };
            to = finish;
            if (to < from) return error.NullRange;
        }
        s = std.mem.trimStart(u8, s, " \t");
        // parsecmd inserts a separator after an initial run of ! and |.
        const attached = std.mem.findNone(u8, s, "!|") orelse s.len;
        const token = if (s.len == 0) "p" else if (attached != 0) s[0..attached] else s[0 .. std.mem.findAny(u8, s, " \t\r") orelse s.len];
        const args = if (s.len == 0) "" else std.mem.trimStart(u8, s[token.len..], " \t\r");
        const prefix = token.len > 1 and token[0] == 'd';
        const cmd = token[@intFromBool(prefix)..];
        const spec = for (commands) |item| {
            if (eq(item.name, cmd)) break item;
        } else return error.IllegalCommand;
        const op: u8 = if (eq(cmd, "help")) help_op else if (eq(cmd, "||")) raw_pipe else cmd[0];
        const composing = std.mem.findScalar(u8, "aAmMrR", op) != null;
        if (args.len != 0 and !spec.args) {
            try r.out.print("!{s} doesn't take an argument\n", .{cmd});
            return true;
        }
        if ((op == '|' or op == raw_pipe) and args.len == 0) {
            try r.out.writeAll("!usage: | cmd\n");
            return true;
        }
        if (r.singleton and op == 'i') return error.IllegalCommand;
        if ((from == 0 and to == 0) or (global and last == 0)) return r.atTop(op, args);
        if (from == 0 or to < from or to > last) return error.Address;
        var any = false;
        for (from..to + 1) |id| {
            loc.id = id;
            if (search) |*pattern| if (!try pattern.matches(r, &loc)) continue;
            any = true;
            const root_id = if (loc.depth == 0) id else loc.parents[0];
            const saving = composing or op == 's' or op == 'w' or op == 'f';
            // Delay a combined delete until saving or mailing succeeds.
            if (prefix and !saving) try r.mark(root_id);
            if (prefix and op == 'p') {
                // dp advances within this sibling list, never up to a parent.
                if (id == last) {
                    r.cur = loc;
                    return error.Address;
                }
                loc.id += 1;
            }
            const m = &loc.items[loc.id - 1];
            const label = try loc.label(r.a);
            switch (op) {
                help_op => try r.help(loc),
                'x' => return false,
                'q' => {
                    try r.flushDeleted();
                    return false;
                },
                '=' => try r.out.print("{d}\n", .{loc.visible(id, loc.depth)}),
                'H' => try header(r.a, m, label, 0, r.out),
                'b' => try r.browse(loc),
                'i', 'y' => {},
                'd', 'u' => {
                    if (op == 'd') try r.mark(root_id) else _ = r.deleted.remove(r.messages[root_id - 1].raw.ptr);
                    r.cur = .{ .items = r.messages, .id = root_id, .natural = loc.natural };
                },
                'h' => {
                    try summary(r, r.out, label, m);
                    try r.out.writeByte('\n');
                },
                'a', 'A', 'm', 'M', 'r', 'R' => {
                    r.compose(&loc, cmd, args) catch |err| switch (err) {
                        error.MailFailed => continue,
                        else => return err,
                    };
                    if (prefix) try r.mark(root_id);
                },
                '!' => try r.shell(args, null),
                '|' => try r.shell(args, m.body),
                raw_pipe => try r.shell(args, m.raw),
                'p' => try r.print(&loc, label, true),
                'P' => try r.out.writeAll(m.raw),
                's', 'w', 'f' => {
                    const path = args;
                    const root = if (loc.depth == 0) m else &r.messages[loc.parents[0] - 1];
                    const save = r.save orelse return error.MissingFilename;
                    const result = if (op == 'f')
                        save.bySender(r.io, r.a, r.out, m, root)
                    else
                        save.store(r.io, r.a, r.out, m, root, op == 's', path);
                    result catch |err| {
                        if (err == error.ReservedMailbox) continue;
                        if (err == error.Canceled or err == error.OutOfMemory or err == error.WriteFailed) return err;
                        if (err == error.MissingFilename)
                            std.debug.print("!usage: {c} filename\n", .{op})
                        else
                            std.debug.print("!can't open {s}: {s}\n", .{ if (op == 'f') m.field("from") else if (path.len != 0) path else m.filename, @import("metadata.zig").errorText(err) });
                        continue;
                    };
                    try r.stored.put(save.permanent, m, {});
                    if (prefix) try r.mark(root_id);
                },
                '"' => try quoted(r.a, r.out, m),
                else => return error.IllegalCommand,
            }
            if (saving or op == '!' or op == '|' or op == raw_pipe or op == 'p' or op == 'P' or op == '"' or op == 'i' or op == 'y') r.cur = loc;
            if ((prefix or op == 'd') and r.singleton) {
                try r.flushDeleted();
                return false;
            }
        }
        if (!any) return r.atTop(op, args);
        if (op == 'i' or op == 'y') try r.incorporate(r.cur);
        if (op == 'y') try r.flushDeleted();
        return true;
    }
    fn interact(r: *Reader, gpa: Alloc, in: *Io.Reader) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        r.a = arena.allocator();
        while (true) {
            _ = arena.reset(.retain_capacity);
            if (r.cur.id != 0) try r.cur.write(r.out);
            try r.out.writeAll(": ");
            try r.out.flush();
            var line = Io.Writer.Allocating.init(r.a);
            _ = try in.streamDelimiterEnding(&line.writer, '\n');
            // readline discards an unfinished command on EOF.
            if (in.bufferedLen() == 0) return r.flushDeleted();
            in.toss(1);
            if (!(r.command(line.written()) catch |err| {
                try r.out.writeAll(switch (err) {
                    error.InvalidMailbox => "!invalid mailbox\n",
                    error.MailboxChanged => "!mailbox changed\n",
                    error.Address, error.Overflow => "!address\n",
                    error.NoParts => "!no sub parts\n",
                    error.NullRange => "!null address range\n",
                    error.Search => "!search\n",
                    error.InvalidPattern, error.TooManyGroups => "!badly formed regular expression\n",
                    error.NoReplyAddress => "!no reply address\n",
                    error.BadRecipient => "!invalid address\n",
                    error.DeliveryUnavailable => "!mailer unavailable\n",
                    error.IllegalCommand => "!illegal command\n",
                    error.MissingFilename => "!missing filename\n",
                    else => return err,
                });
                continue;
            })) return;
        }
    }
};
// upas/misc/mail.rc matches prefixes on the first argument.
// Keep the port's -S and -n reader shortcuts as well.
pub fn readMail(args: []const [:0]const u8) bool {
    if (args.len == 0) return true;
    const first = args[0];
    return first.len >= 2 and first[0] == '-' and std.mem.indexOfScalar(u8, "frcmSn", first[1]) != null;
}

const Singleton = struct {
    box: Str,
    id: usize,
    part: ?usize = null,

    fn component(s: Str) ?usize {
        if (s.len == 0 or s[0] == '0') return null;
        for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
        return std.fmt.parseInt(usize, s, 10) catch null;
    }

    fn parse(path: Str) ?Singleton {
        var parts = std.mem.splitScalar(u8, path, '/');
        const box = parts.next().?;
        const id = component(parts.next() orelse return null) orelse return null;
        // dosingleton returns as soon as the first child matches.
        const part = if (parts.next()) |p| component(p) orelse return null else null;
        return .{ .box = box, .id = id, .part = part };
    }
};

fn noMessage(out: *Io.Writer) !u8 {
    try out.writeAll("no message\n");
    return 0;
}

pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var path: ?Str = null;
    var service: ?Str = null;
    var reverse = true;
    var natural = false;
    var single: ?Str = null;
    var create = false;
    var rest = args;
    while (rest.len != 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const opt = rest[0];
        rest = rest[1..];
        if (eq(opt, "--")) break;
        for (opt[1..], 2..) |flag, next| switch (flag) {
            'r' => reverse = false,
            'n' => {
                natural = true;
                reverse = false;
            },
            'c' => create = true,
            'S', 'f', 's' => {
                const value = if (next < opt.len) opt[next..] else blk: {
                    if (rest.len == 0) return error.Usage;
                    const arg = rest[0];
                    rest = rest[1..];
                    break :blk arg;
                };
                if (flag == 'S') service = value else if (flag == 's') single = value else path = value;
                break;
            },
            else => return error.Usage,
        };
    }
    if (create) {
        const folder = if (rest.len != 0) rest[0] else try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail" });
        try Io.Dir.cwd().createDirPath(io, folder);
        const file = try std.fs.path.join(a, &.{ folder, "mbox" });
        const f = try Io.Dir.cwd().createFile(io, file, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        f.close(io);
        std.debug.print("creating new mbox: {s}\n", .{file});
        return 0;
    }
    if (rest.len != 0) return error.Usage;
    // With an explicit service, -f names a mounted mailbox. Keep the
    // standalone reader's local -f behavior when no service is supplied.
    var box: Str = "mbox";
    var selection: ?Singleton = null;
    if (single) |item| {
        // A local -s file remains usable without an explicit service.
        path = item;
        const address = Singleton.parse(item);
        if (service == null and address != null) {
            if (Io.Dir.cwd().statFile(io, item, .{})) |_| {} else |err| switch (err) {
                error.FileNotFound, error.NotDir => service = "mail",
                else => return err,
            }
        }
        if (service != null) selection = address orelse return noMessage(out);
    }
    if (service != null and path != null) {
        box = if (selection) |sel| sel.box else path.?;
        if (!@import("post9p.zig").validName(box) or std.mem.findAny(u8, box, "!\r\n\t") != null) return error.BadMailboxName;
        path = null;
    }
    if (path == null and service == null) {
        const local = try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail", "mbox" });
        if (Io.Dir.cwd().statFile(io, local, .{})) |_| path = local else |_| service = "mail";
    }
    const messages = if (path) |file| try mailbox.mbox(a, try mail.load(io, a, env, file)) else try readRemote(io, a, env, user, service.?, box, .{ .only = if (selection) |sel| sel.id else null });
    if (reverse) std.mem.reverse(Message, messages);
    var viewer = Viewer{ .io = io, .env = env };
    defer viewer.close();
    var reader = Reader{ .io = io, .a = a, .out = out, .viewer = &viewer, .reverse = reverse, .messages = messages, .cur = .{ .items = messages } };
    defer gpa.free(reader.grown);
    reader.singleton = selection != null;
    reader.natural = natural and path == null;
    reader.box = box;
    if (natural and path == null and selection == null) reader.cur.natural = messages;
    reader.save = .{
        .permanent = a,
        .gpa = gpa,
        .user = user,
        .box = box,
        .source = path orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse ".", "mail", box }),
        .service = if (path == null) service else null,
        .env = env,
    };
    if (single != null) {
        if (messages.len == 0) return noMessage(out);
        reader.cur.id = 1;
        if (selection) |sel| {
            if (sel.part) |part| {
                reader.cur.descend() catch return noMessage(out);
                if (part > reader.cur.items.len) return noMessage(out);
                reader.cur.id = part;
            }
        }
        // Direct server display copies the body up to its last byte.
        try reader.print(&reader.cur, try reader.cur.label(a), selection == null);
    } else try out.print("{d} message{s}\n", .{ messages.len, if (messages.len == 1) "" else "s" });
    // ! commands share stdin. Keep the next line available to rc.
    var buf: [1]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    try reader.interact(gpa, &stdin.interface);
    return 0;
}

test "nedmail summary dates use RFC and Unix fields with the original half-year threshold" {
    const t = std.testing;
    var buf: [96]u8 = undefined;
    const now = 1_700_000_000;
    try t.expectEqualStrings(" 6/01 11:22", try dateField(t.io, null, now, "Sun, 1 Jun 2035 11:22:33 -0500", &buf));
    try t.expectEqualStrings(" 1/02  2001", try dateField(t.io, null, now, "Mon Jan 2 03:04:05 PST 2001", &buf));
    try t.expectEqualStrings("12/25 16:30", try dateField(t.io, null, now, "Fri Dec 25 16:30:08 UTC 2031", &buf));
    try t.expectEqualStrings("Wed Jan 2 ", try dateField(t.io, null, now, "Wed Jan 2 11:22:33 2003", &buf));
    // January is passed as month one (February) for the age calculation.
    const threshold = 31 * 86400 + 365 * 86400 / 2;
    try t.expectEqualStrings(" 1/01 03:04", try dateField(t.io, "/missing-zone", threshold - 1, "Thu Jan 1 03:04:05 GMT 1970", &buf));
    try t.expectEqualStrings(" 1/01  1970", try dateField(t.io, "/missing-zone", threshold, "Thu Jan 1 03:04:05 GMT 1970", &buf));
}

test "nedmail h aligns sender columns and searches the displayed date and subject" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "From alice Mon Jan 2 03:04:05 PST 2001\nSubject: hello\n\nbody\n" ++
        "From someone@example.com Wed Jan 2 11:22:33 2003\nSubject: text\n\nbody\n" ++
        "From Élodie Mon, 9 JAN 2006 08:03 -0700\nSubject: test\n\nbody\n" ++
        "From alice Thu, 7 Sep 2017 23:59 +0500\nSubject: \n\nbody\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command(",h"));
    try t.expect(try reader.command("g/2001 alice +hello$/="));
    try t.expectEqualStrings("1           21   1/02  2001 alice               hello\n" ++
        "2           20   Wed Jan 2  someone@example.com text\n" ++
        "3           20   1/09  2006 Élodie              test\n" ++
        "4           16   9/07  2017 alice\n1\n", out.written());
}

test "nedmail h limits nested senders by runes only when a subject follows" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const envelope = "From alice Wed\n";
    var letter = Message{ .raw = envelope ++ "abc", .unixheader = envelope };
    try letter.fields.put(a, "subject", "intro");
    try letter.parts.append(a, .{ .raw = "abcde" });
    const part = &letter.parts.items[0];
    try part.fields.put(a, "from", "Élodie@example.invalid");
    try part.fields.put(a, "date", "März");
    try part.fields.put(a, "subject", "attached");
    var out = Io.Writer.Allocating.init(a);
    const messages = &[_]Message{letter};
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1h"));
    try t.expect(try reader.command("1.1h"));
    try part.fields.put(a, "subject", "");
    try t.expect(try reader.command("1.1h"));
    try part.fields.put(a, "subject", "attached");
    reader.longest_from = 17;
    try t.expect(try reader.command("1.1h"));
    try part.fields.put(a, "date", "éééééééééé");
    try t.expect(try reader.command("1.1h"));
    try t.expectEqualStrings("1   H        3          Wed alice        intro\n" ++
        "1.1          5         März Élodie@examp attached\n" ++
        "1.1          5         März Élodie@example.invalid\n" ++
        "1.1          5         März Élodie@example.in attached\n" ++
        "1.1          5      ééééééé Élodie@example.in attached\n", out.written());
}

test "nedmail incorporation retains selected and stored letters through repeated prepends" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env.init(a);
    defer env.deinit();
    const one = "From alice Tue\nSubject: first\n\nbody\n";
    const two = "From bob Wed\nSubject: second\n\nmore\n";
    const three = "From eve Thu\nSubject: third\n\nlast\n";
    const messages = try mailbox.mbox(a, one);
    var out = Io.Writer.Allocating.init(a);
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "inbox" });
    var reader = Reader{
        .io = t.io,
        .messages = messages,
        .cur = .{ .items = messages, .id = 1 },
        .reverse = true,
        .save = .{ .gpa = t.allocator, .permanent = a, .source = path, .box = "mbox", .env = &env, .user = "fixture", .service = null },
        .out = &out.writer,
        .a = a,
    };
    defer t.allocator.free(reader.grown);
    try reader.stored.put(a, &messages[0], {});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inbox", .data = one ++ two });
    try t.expect(try reader.command("i"));
    try t.expect(try reader.command("i"));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inbox", .data = one ++ two ++ three });
    try t.expect(try reader.command("y"));
    try t.expect(try reader.command("="));
    try t.expectEqualStrings("1 new message\n1 new message\n3\n", out.written());
    try t.expect(reader.stored.contains(&reader.messages[2]));
    try t.expectEqualStrings(three, reader.messages[0].raw);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inbox", .data = two });
    try t.expectError(error.MailboxChanged, reader.command("i"));
    try t.expectEqualStrings(one, reader.cur.items[reader.cur.id - 1].raw);
}

test "nedmail deletion refuses stale and concurrently extended local mailboxes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env.init(a);
    defer env.deinit();
    const one = "From a Tue\nSubject: first\n\none\n";
    const two = "From b Wed\nSubject: other\n\ntwo\n";
    const messages = try mailbox.mbox(a, one);
    var out = Io.Writer.Allocating.init(a);
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "inbox" });
    var reader = Reader{
        .io = t.io,
        .messages = messages,
        .cur = .{ .items = messages },
        .reverse = true,
        .save = .{ .gpa = t.allocator, .permanent = a, .source = path, .box = "mbox", .env = &env, .user = "fixture", .service = null },
        .out = &out.writer,
        .a = a,
    };
    defer t.allocator.free(reader.grown);
    try t.expect(try reader.command("1d"));
    for ([_]Str{ two, one ++ two }) |changed| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "inbox", .data = changed });
        try t.expectError(error.MailboxChanged, reader.command("q"));
        try t.expectEqualStrings(changed, try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited));
        try t.expectEqual(1, reader.deleted.count());
    }
    try t.expect(try reader.command("y"));
    try t.expectEqualStrings(two, try tmp.dir.readFileAlloc(t.io, "inbox", a, .unlimited));
    try t.expectEqualStrings(two, reader.cur.items[reader.cur.id - 1].raw);
    try t.expectEqual(0, reader.deleted.count());
}

test "nedmail raw search matches overlapping reads and terminates at NUL" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw: [4208]u8 = undefined;
    @memset(&raw, 'a');
    @memcpy(raw[0..26], "Subject: type text/plain\n\n");
    @memcpy(raw[3500..3505], "begin");
    @memcpy(raw[3968..3972], "left");
    @memcpy(raw[4091..4105], "rightmatchend\n");
    @memcpy(raw[4200..], "\x00hidden\n");
    const messages = try mailbox.mbox(a, &raw);
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    for ([_]Str{ "g%begin.*end%=", "g%left.*end%=", "g%rightmatch%=", "g%^left%=", "g%right$%=", "g%hidden%=" }) |cmd|
        try t.expect(try reader.command(cmd));
    try t.expectEqualStrings("0\n1\n1\n1\n1\n0\n", out.written());
}

test "nedmail signed searches and range endpoints follow parseaddr" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "From f\nSubject: 12345678901234567890123456789012345678901234567890hidden\n\none\n" ++
        "From f\nSubject: second\n\ntwo\nFrom f\nSubject: third\n\nthree\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    for ([_]Str{ "+%one%=", "-/^1/=", "+$=", "+.=", "1++=", "1,+2=", "1-/^2/=", "1+%two%=", "1+$=", "3-?^2?=", "g/hidden/=", "g%hidden%=" }) |cmd|
        try t.expect(try reader.command(cmd));
    try t.expectEqualStrings("1\n1\n3\n0\n3\n1\n2\n2\n2\n3\n2\n0\n1\n", out.written());
    try t.expectError(error.NullRange, reader.command("2,,="));
    try t.expectError(error.NullRange, reader.command("2,+="));
    try t.expectError(error.Search, reader.command("+?^1?="));
}

test "nedmail browsing starts ten headers at each range or global match" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var raw = Io.Writer.Allocating.init(a);
    for (0..12) |_| try raw.writer.writeAll("From \nSubject: type text/plain\n\nbody1\n");
    const messages = try mailbox.mbox(a, raw.written());
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1,2b"));
    try t.expectEqual(11, reader.cur.id);
    try t.expectEqual(20, std.mem.count(u8, out.written(), "\n"));
    try t.expect(std.mem.startsWith(u8, out.written(), "1      text/plain     32  \n"));
    out.clearRetainingCapacity();
    try t.expect(try reader.command("g/^11 /b"));
    try t.expectEqual(12, reader.cur.id);
    try t.expectEqualStrings("11     text/plain     32  \n12     text/plain     32  \n", out.written());
    out.clearRetainingCapacity();
    try t.expect(try reader.command("g/missing/b"));
    try t.expectEqual(10, reader.cur.id);
    try t.expectEqual(10, std.mem.count(u8, out.written(), "\n"));
}

test "nedmail zero address and unexpected arguments preserve the C prompt sequence" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "Subject: letter\n\nbody\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages, .id = 1 }, .out = &out.writer, .a = a };
    var input = Io.Reader.fixed("0h\n=\n0p\n=\nH\n1h bad\nb 2\nq extra\n= ignored\n1q\n");
    try reader.interact(t.allocator, &input);
    try t.expectEqualStrings("1: 1: 1\n1: : 0\n: : !h doesn't take an argument\n: !b doesn't take an argument\n: !q doesn't take an argument\n: 0\n: ", out.written());
}

test "nedmail addresses traverse MIME sibling lists without crossing parents" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "From a Thu Jan 1\nContent-Type: multipart/mixed; boundary=b\n\n" ++
        "--b\nContent-Type: text/plain\n\nfirst\n" ++
        "--b\nContent-Type: message/rfc822\n\nSubject: inner\n\ntext\n--b--\n" ++
        "From b Fri Jan 2\nSubject: second\n\nlast\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1.1,1.$="));
    try t.expectEqualStrings("1\n2\n", out.written());
    try t.expectError(error.NullRange, reader.command("1.1,2="));
    try t.expect(try reader.command("1.2.1p"));
    try t.expectEqualStrings("1.2.1", try reader.cur.label(a));
    try t.expect(try reader.command(""));
    try t.expectEqualStrings("2", try reader.cur.label(a));
    try t.expectError(error.Address, reader.command(""));
}

test "nedmail p formats HTML at 40 columns while P preserves the MIME source" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "Content-Type: text/html; charset=utf-8\n\n" ++
        "<title>omit</title><p>Café &amp; tea with one two three four five six seven eight nine.</p>" ++
        "<script>hidden</script><p>After<br>break</p>";
    const messages = try mailbox.mbox(a, raw);
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1p"));
    try t.expectEqualStrings("Content-Type: text/html; charset=utf-8\n\n!htmlfmt\n" ++
        "Café & tea with one two three four five\nsix seven eight nine.\n\nAfter\nbreak\n!\n", out.written());
    out.writer.end = 0;
    try t.expect(try reader.command("1P"));
    try t.expectEqualStrings(raw, out.written());
}

test "nedmail H and h use the last recognized header and explicit empty fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    const inputs = [_]Str{
        "From: Old <old>\nFrom: New <new>\nSubject: first\nsUbJEct: last\nContent-Type: text/plain; name=one\nContent-Type: text/markdown; name=two\n\nbody\n",
        "From: Old <old>\nFrom:\nSubject: first\nSubject:\nContent-Type: text/plain\nContent-Type:\n\nbody\n",
        "From: alice\nSubject:\n  folded\nContent-Type: text/html\nContent-Disposition: attachment; filename=one\nContent-Disposition: attachment; filename=two\n\nbody\n",
    };
    for (inputs) |input| {
        const messages = try mailbox.mbox(a, input);
        var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
        try t.expect(try reader.command("1H"));
        try t.expect(try reader.command("1h"));
        try t.expectEqualStrings(input, messages[0].raw);
    }
    try t.expectEqualStrings("1    text/markdown               140    (file,one)(from,new)(subj,last)\n" ++
        "1          140              new          last\n" ++
        "1                                91     \n" ++
        "1           91  \n" ++
        "1    text/html                   152    (file,two)(from,alice)(subj,folded)\n" ++
        "1          152              alice        folded\n", out.written());
}

test "nedmail H bounds fields and widens the seventh level relative to its selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nodes: [8]Message = undefined;
    const bytes: [123]u8 = @splat('x');
    const mime: [127]u8 = @splat('m');
    const subject: [399]u8 = @splat('s');
    for (&nodes, 0..) |*node, i| {
        node.* = .{ .raw = bytes[0 .. 123 - i], .mime = if (i == 7) &mime else "message/rfc822" };
        if (i != 0) nodes[i - 1].parts.items = nodes[i..][0..1];
    }
    nodes[0].filename = "message.eml";
    try nodes[0].fields.put(a, "from", "Alice <alice>, Bob <bob>");
    try nodes[0].fields.put(a, "subject", "demo");
    try nodes[6].fields.put(a, "subject", &subject);
    const messages = nodes[0..1];
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1H"));
    try t.expect(try reader.command("1.1.1.1.1.1.1H"));
    try t.expectEqualStrings("1    message/rfc822              123    (file,message.eml)(from,alice bob)(subj,demo)\n" ++
        "1.1    message/rfc822            122    \n" ++
        "1.1.1    message/rfc822          121    \n" ++
        "1.1.1.1    message/rfc822        120    \n" ++
        "1.1.1.1.1    message/rfc822      119    \n" ++
        "1.1.1.1.1.1    message/rfc822    118    \n" ++
        "1.1.1.1.1.1.1    message/rfc822                                  117    (subj," ++ subject[0..177] ++ "\n" ++
        "1.1.1.1.1.1.1.1    " ++ mime[0..44] ++ "  116    \n" ++
        "1.1.1.1.1.1.1    message/rfc822  117    (subj," ++ subject[0..209] ++ "\n" ++
        "1.1.1.1.1.1.1.1    " ++ mime[0..44] ++ " 116    \n", out.written());
}

test "nedmail quotes txt alternatives and complete Brdline records" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    // quotecmd and printpartindented output from the original reader.
    const multi = try Message.parse(a, "From: Alice <alice>, Bob <bob>\nDate: Wed\nContent-Type: multipart/alternative; boundary=b\n\n" ++
        "--b\nContent-Type: text/html\n\nHTML\n" ++
        "--b\nContent-Type: text/markdown\n\nMarkdown\n\n--b--\n", 0);
    try quoted(a, &out.writer, &multi);
    const plain = try Message.parse(a, "\nkeep\x00skip\n\npartial", 0);
    try quoted(a, &out.writer, &plain);
    const long = try Message.parse(a, "\nbegin\n" ++ @as([8192]u8, @splat('x')) ++ "\nend\n", 0);
    try quoted(a, &out.writer, &long);
    try t.expectEqualStrings("\nOn Wed, alice bob wrote:\n\n> Markdown\n> \n\n\n> keep\n> \n\n\n> begin\n\n", out.written());

    out.writer.end = 0;
    const encoded = try Message.parse(a, "Content-Type: multipart/mixed; boundary=b\n\n" ++
        "--b\nContent-Type: text/plain\nContent-Transfer-Encoding: base64\n\nYWJj\n--b--\n", 0);
    try quoted(a, &out.writer, &encoded);
    try t.expectEqualStrings("\n\n\n", out.written());
}

test "nedmail prefers plain alternatives and renders a selected HTML part" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "Content-Type: multipart/alternative; boundary=b\n\n" ++
        "--b\nContent-Type: text/html\n\n<p>tea &amp; toast</p>\n" ++
        "--b\nContent-Type: text/plain\n\nplain version\n--b--\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1p"));
    try t.expectEqualStrings("Content-Type: multipart/alternative; boundary=b\n\nplain version\n", out.written());
    out.writer.end = 0;
    try t.expect(try reader.command("1.1p"));
    try t.expectEqualStrings("!htmlfmt\ntea & toast\n!\n", out.written());
}

test "nedmail related parts use original mailbox paths and display inline content only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "Content-Type: multipart/related; boundary=z\n\n" ++
        "--z\nContent-Type: text/html\n\n<p>html</p>\n" ++
        "--z\nContent-Type: text/plain\nContent-Disposition: inline\n\nbody\n" ++
        "--z\nContent-Type: image/png\nContent-Disposition: attachment; filename=\"a file.png\"\n\nprivate\n--z--\n");
    messages[0].remote_id = 7;
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1p"));
    try t.expectEqualStrings("Content-Type: multipart/related; boundary=z\n\n!htmlfmt\nhtml\n!\n" ++
        "\n--- 1.2 text/plain 58  mbox/7/2/body.txt\n\nbody" ++
        "\n!--- 1.3 image/png 87 (file,a file.png) mbox/7/3/body.png\n", out.written());
}

test "nedmail opens attached RFC 822 letters through the MIME display path" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = try mailbox.mbox(a, "Content-Type: multipart/mixed; boundary=z\n\n" ++
        "--z\nContent-Type: message/rfc822\n\nSubject: nested\nContent-Type: text/html\n\n<p>hi &amp; bye</p>\n--z--\n");
    var out = Io.Writer.Allocating.init(a);
    var reader = Reader{ .io = t.io, .messages = messages, .cur = .{ .items = messages }, .out = &out.writer, .a = a };
    try t.expect(try reader.command("1.1p"));
    try t.expectEqualStrings("Subject: nested\nContent-Type: text/html\n\n!htmlfmt\nhi & bye\n!\n", out.written());
}
