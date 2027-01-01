// Acme Mail reads a numbered upas/fs mailbox through the existing 9P client.
const std = @import("std");
const acme = @import("acme.zig");
const mailbox = @import("mailbox.zig");
const calendar = @import("calendar.zig");
const Message = mailbox.Message;
const quote = @import("flags.zig").quote;
const plumb = @import("plumb.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn envelope(m: *const Message) struct { from: Str, date: Str } {
    var words = std.mem.tokenizeAny(u8, m.unixheader, " \t\r\n");
    _ = words.next();
    const sender = words.next() orelse "";
    return .{ .from = if (m.field("from").len > 0) m.field("from") else sender, .date = std.mem.trim(u8, words.rest(), " \t\r\n") };
}
fn date(out: *Io.Writer, raw: Str, year: i64) !void {
    var it = std.mem.tokenizeAny(u8, raw, " \t");
    var fields: [6]Str = undefined;
    for (&fields) |*field| field.* = it.next() orelse return out.writeAll(raw);
    if (std.ascii.isDigit(fields[1][0])) std.mem.swap(Str, &fields[1], &fields[2]);
    const y = std.fmt.parseInt(i32, fields[5], 10) catch 0;
    const stamp = if (y == year) fields[3][0..@min(fields[3].len, 5)] else fields[5];
    try out.print("{s} {s} {s} {s} ", .{ fields[0], fields[2], fields[1], stamp });
}
fn column(out: *Io.Writer, s: Str, width: usize) !void {
    const view = std.unicode.Utf8View.init(s) catch return out.writeAll(s);
    var iter = view.iterator();
    var i: usize = 0;
    while (i < width) : (i += 1) try out.writeAll(iter.nextCodepointSlice() orelse " ");
}
fn listing(a: Alloc, out: *Io.Writer, messages: []const Message, short: u8, year: i64) !void {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = &messages[i];
        const meta = envelope(m);
        const from = try mailbox.words(a, meta.from);
        const subject = try mailbox.words(a, m.field("subject"));
        try out.print("{d}/", .{m.remote_id orelse i + 1});
        if (short != 0) {
            try out.writeByte(' ');
            try column(out, from, if (short == 1) 30 else 10);
            if (subject.len > 0) {
                try out.writeAll("  ");
                try column(out, subject, if (short == 1) 30 else 25);
            }
        } else {
            try out.print("\t{s}\t", .{from});
            try date(out, meta.date, year);
            if (!std.mem.startsWith(u8, m.mime, "text/") and !std.mem.startsWith(u8, m.mime, "multipart/")) try out.print("\t({s})", .{m.mime});
            if (subject.len > 0) try out.print("\n\t{s}", .{subject});
        }
        try out.writeByte('\n');
    }
}
fn headers(a: Alloc, out: *Io.Writer, m: *const Message) !void {
    const meta = envelope(m);
    if (meta.from.len != 0) {
        try out.writeAll("From: ");
        try out.writeAll(try mailbox.addresses(a, meta.from, ", "));
        try out.writeByte('\n');
    }
    if (meta.date.len > 0) try out.print("Date: {s}\n", .{meta.date});
    for ([_]Str{ "to", "cc" }, [_]Str{ "To", "CC" }) |key, label| {
        if (m.field(key).len == 0) continue;
        try out.print("{s}: ", .{label});
        try out.writeAll(try mailbox.addresses(a, m.field(key), ", "));
        try out.writeByte('\n');
    }
    if (m.field("subject").len > 0) try out.print("Subject: {s}\n", .{try mailbox.words(a, m.field("subject"))});
    try out.writeByte('\n');
}

const formats = [_]struct { mime: Str, port: Str, suffix: Str }{
    .{ .mime = "image/gif", .port = "image", .suffix = ".gif" },
    .{ .mime = "image/jpeg", .port = "image", .suffix = ".jpg" },
    .{ .mime = "image/jpeg", .port = "image", .suffix = ".jpeg" },
    .{ .mime = "image/png", .port = "image", .suffix = ".png" },
    .{ .mime = "application/postscript", .port = "postscript", .suffix = ".ps" },
    .{ .mime = "application/pdf", .port = "postscript", .suffix = ".pdf" },
    .{ .mime = "application/msword", .port = "msword", .suffix = ".doc" },
    .{ .mime = "application/rtf", .port = "msword", .suffix = ".rtf" },
};
fn printable(mime: Str) bool {
    for ([_]Str{ "text", "text/plain", "message/rfc822", "text/richtext", "text/tab-separated-values", "application/octet-stream" }) |t| if (eq(t, mime)) return true;
    return false;
}

// acme/mail/html.c formats the decoded body for both display and reply.
fn readBody(a: Alloc, m: *const Message, out: *Io.Writer) !void {
    if (eq(m.mime, "text/html")) return @import("htmlfmt.zig").renderUtf8(a, m.body, null, out);
    try out.writeAll(m.body);
}

const Display = struct {
    a: Alloc,
    out: *Io.Writer,
    root: Str,
    home: Str,

    fn attachment(d: Display, m: *const Message, path: Str) !void {
        // This line is selectable as an Acme command. Never let a MIME
        // filename choose the directory or introduce another command.
        const basename = if (std.mem.findLastAny(u8, m.filename, "/\\:")) |i| m.filename[i + 1 ..] else m.filename;
        var name = basename;
        if (name.len == 0 or eq(name, ".") or eq(name, "..") or std.mem.findAny(u8, name, "\x00\r\n") != null) {
            name = "a";
            for (formats) |f| if (eq(m.mime, f.mime)) {
                name = try std.mem.concat(d.a, u8, &.{ "a", f.suffix });
                break;
            };
        }
        try d.out.writeAll("\t9p read ");
        try @import("flags.zig").quote(d.out, try std.mem.concat(d.a, u8, &.{ d.root, path, "body" }));
        try d.out.writeAll(" > ");
        try @import("flags.zig").quote(d.out, try std.mem.concat(d.a, u8, &.{ d.home, "/", name }));
        try d.out.writeByte('\n');
    }

    fn render(d: Display, m: *const Message, path: Str) anyerror!void {
        const text = eq(m.mime, "text") or std.mem.startsWith(u8, m.mime, "text/");
        const file = m.filename.len != 0 or std.ascii.eqlIgnoreCase(std.mem.sliceTo(m.field("content-disposition"), ';'), "attachment");
        if (text and file and path.len != 0) try d.attachment(m, path);
        if (!eq(m.mime, "message/rfc822")) try headers(d.a, d.out, m);
        if (m.parts.items.len == 0) {
            if (!text or (file and path.len == 0)) try d.attachment(m, path);
            if (text) try readBody(d.a, m, d.out);
            return;
        }
        const alternative = eq(m.mime, "multipart/alternative");
        var selected: usize = 0;
        if (alternative) for (m.parts.items, 0..) |part, i| {
            if (printable(part.mime)) {
                selected = i;
                break;
            }
        };
        for (m.parts.items, 0..) |*part, i| {
            if (alternative and i != selected) continue;
            const sub = try std.fmt.allocPrint(d.a, "{s}{d}/", .{ path, i + 1 });
            if (i > 0) try d.out.print("\n===> {s} ({s}) []\n", .{ sub, part.mime });
            if (part.parts.items.len != 0 or std.mem.startsWith(u8, part.mime, "text/") or eq(part.mime, "text"))
                try d.render(part, sub)
            else
                try d.attachment(part, sub);
        }
    }
};

const App = struct {
    io: Io,
    allocator: Alloc,
    address: Str,
    user: Str,
    name: Str,
    // The mailbox event reader can block while a message window updates
    // the menu. Keep a separate 9P connection for serialized menu edits.
    box: acme.Window = undefined,
    mutex: Io.Mutex = .init,
    states: []State,
    message_arena: std.heap.ArenaAllocator,
    env: *const std.process.Environ.Map,
    service: Str,
    outgoing: ?Str,
    short: u8,
    mail_address: Str,
    plumber: Str,
    control_path: Str,
    mailbox_name: Str,
    next: std.atomic.Value(u32) = .init(1),
    group: Io.Group = .init,
    children: std.AutoHashMapUnmanaged(u32, void) = .empty,
    warned: bool = false,
    closing: bool = false,

    fn window(app: *App, w: *acme.Window, a: Alloc, name: Str, tag: Str, body: Str) !void {
        try w.connect(app.io, app.address, app.user, null);
        w.session.client.quiet = true;
        errdefer w.close(app.io);
        errdefer w.ctl("delete\n") catch {};
        try w.ctl(try std.fmt.allocPrint(a, "name {s}\n", .{name}));
        if (tag.len != 0) try w.write("tag", tag);
        if (body.len > 0) try w.write("body", body);
        try w.ctl("clean\n");
        try w.write("addr", "#0");
        try w.ctl("dot=addr\nshow\n");
    }
    const State = struct {
        message: *const Message,
        marked: bool = false,
        removed: bool = false,
        opened: bool = false,
        window_id: ?u32 = null,
        reply_id: ?u32 = null,
    };
    const deleted = "(deleted)-";
    const Row = struct { start: usize, first_end: usize, end: usize, id: ?usize };

    fn nextRow(body: Str, begin: usize) Row {
        const end = begin + (std.mem.findScalar(u8, body[begin..], '\n') orelse body.len - begin);
        const first = body[begin..end];
        const line = if (std.mem.startsWith(u8, first, deleted)) first[deleted.len..] else first;
        var pos = @min(body.len, end + 1);
        while (pos < body.len and body[pos] == '\t') {
            pos += if (std.mem.findScalar(u8, body[pos..], '\n')) |n| n + 1 else body.len - pos;
        }
        const id = if (std.mem.cutScalar(u8, line, '/')) |key| std.fmt.parseInt(usize, key[0], 10) catch null else null;
        return .{ .start = begin, .first_end = end, .end = pos, .id = id };
    }
    fn row(body: Str, id: usize) ?Row {
        var pos: usize = 0;
        while (pos < body.len) {
            const r = nextRow(body, pos);
            if (r.id == id) return r;
            pos = r.end;
        }
        return null;
    }
    // Mailbox numbers can be reused if a service is restarted. Compare
    // the selected bytes in the same server session before committing.
    fn verify(app: *App, s: *@import("client.zig").Session, m: *const Message) !void {
        const path = try std.fmt.allocPrint(app.allocator, "{s}/{d}/rawunix", .{ app.mailbox_name, m.remote_id.? });
        defer app.allocator.free(path);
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

    fn stateById(states: []State, id: usize) ?*State {
        // remoteBox returns its numbered entries in ascending order.
        var left: usize = 0;
        var right = states.len;
        while (left < right) {
            const i = left + (right - left) / 2;
            const number = states[i].message.remote_id.?;
            if (id == number) return if (states[i].removed) null else &states[i];
            if (id < number) right = i else left = i + 1;
        }
        return null;
    }

    const Port = enum { showmail, seemail, sendmail };
    const Session = @import("client.zig").Session;

    fn subscribe(app: *App, session: *Session, port: Port) !void {
        try session.connect(app.io, app.plumber, app.user, "", false);
        errdefer session.close(app.io);
        session.client.quiet = true;
        try session.client.walk(@tagName(port));
        try session.client.open(0);
    }
    fn receive(app: *App, session: *Session, port: Port) Io.Cancelable!void {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(app.allocator);
        var offset: u64 = 0;
        while (true) {
            const bytes = session.client.read(offset) catch return;
            if (bytes.len == 0) return;
            offset += bytes.len;
            pending.appendSlice(app.allocator, bytes) catch return;
            var rest: Str = pending.items;
            while (rest.len > 0) {
                var arena = std.heap.ArenaAllocator.init(app.allocator);
                defer arena.deinit();
                const event = plumb.Message.unpack(arena.allocator(), &rest) catch |err| if (err == error.Incomplete) break else return;
                try app.mutex.lock(app.io);
                defer app.mutex.unlock(app.io);
                if (app.closing) return;
                app.notification(arena.allocator(), port, event) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    std.debug.print("Mail: {s}: {s}\n", .{ @tagName(port), @errorName(err) });
                };
            }
            if (rest.len > 1024 * 1024) return;
            std.mem.copyForwards(u8, pending.items[0..rest.len], rest);
            pending.shrinkRetainingCapacity(rest.len);
        }
    }

    fn matches(m: *const Message, digest: Str) bool {
        var bytes: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(m.raw, &bytes, .{});
        return eq(&std.fmt.bytesToHex(bytes, .lower), digest);
    }

    const Notice = struct { id: usize, digest: Str };
    fn notification(app: *App, a: Alloc, port: Port, event: plumb.Message) !void {
        if (port == .sendmail) {
            // Plumb requests only create an editable draft. Post remains
            // a separate user action, including for a configured marshal.
            return app.draft(a, null, "Mail", event.data, event.attrs.items, "");
        }
        const prefix = if (std.mem.startsWith(u8, event.data, app.name)) app.name else try std.fmt.allocPrint(a, "/mail/fs/{s}/", .{app.mailbox_name});
        if (!std.mem.startsWith(u8, event.data, prefix)) return;
        const component = std.mem.sliceTo(event.data[prefix.len..], '/');
        const id = std.fmt.parseInt(usize, component, 10) catch return;
        const digest = event.lookup("digest") orelse "";
        const exact = stateById(app.states, id);
        const target = if (digest.len == 0 or (exact != null and matches(exact.?.message, digest))) exact else blk: {
            if (port == .seemail) break :blk null;
            for (app.states) |*st| if (!st.removed and matches(st.message, digest)) break :blk st;
            break :blk null;
        };
        if (port == .showmail) {
            if (target) |state| {
                const already_open = state.opened;
                try app.show(state);
                const path = std.mem.trim(u8, event.data[prefix.len + component.len ..], "/");
                if (already_open or path.len != 0) _ = try app.viewer(a, state.message, path);
            }
            return;
        }
        const action = event.lookup("mailtype") orelse return;
        if (eq(action, "new") and target == null) {
            try app.refresh(a, .{ .id = id, .digest = digest });
        } else if (eq(action, "delete")) {
            // The service has already removed this message. Never send a
            // delete to the service in response to a plumber notification.
            const state = target orelse return;
            if (state.marked) return; // Keep conflicting marks for explicit review.
            const text = try app.boxText(a, "body");
            if (row(text, state.message.remote_id.?)) |r| try app.change(text, r.start, r.end, "");
            state.marked = false;
            state.removed = true;
        }
    }

    // Construct the viewer request exclusively from a known message,
    // numbered children and the viewer table. No external path is used.
    fn viewer(app: *App, a: Alloc, m: *const Message, path: Str) !bool {
        var node = m;
        var name = Io.Writer.Allocating.init(a);
        try name.writer.print("{s}{d}/", .{ app.name, m.remote_id.? });
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |piece| {
            if ((eq(piece, "body") or std.mem.startsWith(u8, piece, "body.")) and parts.peek() == null) break;
            const number = std.fmt.parseInt(usize, piece, 10) catch return false;
            if (number == 0 or number > node.parts.items.len) return false;
            node = &node.parts.items[number - 1];
            try name.writer.print("{d}/", .{number});
        }
        const fallback = printable(node.mime) and !std.mem.startsWith(u8, node.mime, "text/");
        for (formats) |f| {
            if (!eq(node.mime, f.mime) and !(fallback and std.ascii.endsWithIgnoreCase(node.filename, f.suffix))) continue;
            try name.writer.print("body{s}", .{f.suffix});
            const msg = plumb.Message{ .src = "Mail", .dst = f.port, .data = name.written() };
            var bytes = Io.Writer.Allocating.init(a);
            try msg.pack(&bytes.writer);
            var s: Session = undefined;
            try s.connect(app.io, app.plumber, app.user, "", false);
            defer s.close(app.io);
            s.client.quiet = true;
            try s.client.walk("send");
            try s.client.open(1);
            try s.client.write(0, bytes.written());
            return true;
        }
        return false;
    }

    fn viewSelection(app: *App, a: Alloc, m: *const Message, text: Str) !bool {
        const source = try std.fmt.allocPrint(a, "{s}/{s}/", .{ app.service, app.mailbox_name });
        const path = if (std.mem.startsWith(u8, text, app.name)) text[app.name.len..] else if (std.mem.startsWith(u8, text, source)) text[source.len..] else text;
        const id = std.mem.sliceTo(path, '/');
        if ((std.fmt.parseInt(usize, id, 10) catch return false) != m.remote_id.?) return false;
        return app.viewer(a, m, path[id.len..]);
    }

    fn show(app: *App, target: *State) !void {
        if (target.opened) {
            const id = target.window_id orelse return;
            var w: acme.Window = undefined;
            try w.connect(app.io, app.address, app.user, id);
            defer w.close(app.io);
            return w.ctl("show\n");
        }
        target.opened = true;
        errdefer target.opened = false;
        // Get can replace the menu snapshot while this window is open.
        const raw = try app.allocator.dupe(u8, target.message.raw);
        errdefer app.allocator.free(raw);
        try app.group.concurrent(app.io, open, .{ app, target.message.remote_id.?, raw, target.marked });
    }

    fn refresh(app: *App, a: Alloc, notice: ?Notice) !void {
        try app.control("refresh", null);
        var next = std.heap.ArenaAllocator.init(app.allocator);
        defer next.deinit();
        const messages = try @import("nedmail.zig").remoteBox(app.io, next.allocator(), app.env, app.user, app.service, app.mailbox_name);
        const states = try next.allocator().alloc(State, messages.len);
        for (messages, states) |*m, *st| st.* = .{ .message = m };
        if (notice) |wanted| {
            const state = stateById(states, wanted.id) orelse return;
            if (wanted.digest.len != 0 and !matches(state.message, wanted.digest)) return;
        }
        const text = try app.boxText(a, "body");
        var pending = false;
        for (app.states) |old| {
            if (old.removed) continue;
            if (stateById(states, old.message.remote_id.?)) |st| {
                if (eq(old.message.raw, st.message.raw)) {
                    st.marked = old.marked;
                    st.opened = old.opened;
                    st.window_id = old.window_id;
                    st.reply_id = old.reply_id;
                    pending = pending or old.marked;
                    continue;
                }
            }
            if (old.opened or old.marked) return error.MailboxChanged;
        }
        var result = Io.Writer.Allocating.init(a);
        const year = calendar.Civil.localTime(app.io, null, Io.Timestamp.now(app.io, .real).toSeconds()).year;
        var lines = std.AutoHashMapUnmanaged(usize, Str).empty;
        var pos: usize = 0;
        while (pos < text.len) {
            const r = nextRow(text, pos);
            pos = r.end;
            if (r.id) |id| try lines.put(a, id, text[r.start..r.end]);
        }
        var i = messages.len;
        while (i != 0) {
            i -= 1;
            const m = &messages[i];
            const id = m.remote_id.?;
            if (stateById(app.states, id)) |old| {
                if (eq(old.message.raw, m.raw)) if (lines.get(id)) |line| {
                    // Keep any Save annotations and menu edits on this row.
                    try result.writer.writeAll(line);
                    continue;
                };
            }
            if (states[i].marked) try result.writer.writeAll(deleted);
            try listing(a, &result.writer, messages[i..][0..1], app.short, year);
        }
        if (!eq(result.written(), text)) try app.change(text, 0, text.len, result.written());
        std.mem.swap(std.heap.ArenaAllocator, &app.message_arena, &next);
        app.states = states;
        try app.box.ctl(if (pending) "dirty\n" else "clean\n");
    }

    fn control(app: *App, data: Str, saving: ?*const Message) !void {
        // A control request must fit into one 9P write. Splitting a delete
        // list would let the server apply only part of the user's action.
        var s: @import("client.zig").Session = undefined;
        try s.connect(app.io, app.mail_address, app.user, "", false);
        defer s.close(app.io);
        if (saving) |m| {
            try app.verify(&s, m);
        } else if (std.mem.startsWith(u8, data, "delete ")) {
            for (app.states) |item| if (item.marked and !item.opened) try app.verify(&s, item.message);
        }
        try s.client.walk(app.control_path);
        try s.client.open(1);
        if (data.len > s.client.unit) return error.CommandTooLong;
        try s.client.write(0, data);
    }
    fn find(app: *App, text: Str) ?*State {
        var path = if (std.mem.startsWith(u8, text, app.name)) text[app.name.len..] else text;
        if (std.mem.startsWith(u8, path, deleted)) path = path[deleted.len..];
        const id = std.fmt.parseInt(usize, std.mem.trimEnd(u8, path, "/"), 10) catch return null;
        return stateById(app.states, id);
    }
    fn look(app: *App, a: Alloc, e: *const acme.Event) !bool {
        const selection = e.target();
        var text = selection.text.bytes();
        if (text.len == 0 and selection.q1 > selection.q0) {
            // Acme omits event text for selections longer than 256 runes.
            const body = try app.boxText(a, "body");
            var pos: usize = 0;
            var begin: usize = 0;
            for (0..selection.q1) |q| {
                if (q == selection.q0) begin = pos;
                const rune = @import("utf.zig").decode(body[pos..]) orelse return false;
                pos += rune.width;
            }
            text = body[begin..pos];
        }
        var matched = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const word = line[0 .. std.mem.findAny(u8, line, " \t\r") orelse line.len];
            const target = app.find(word) orelse continue;
            if (target.opened) {
                _ = app.viewer(a, target.message, "") catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => false,
                };
            }
            try app.show(target);
            matched = true;
        }
        return matched;
    }
    fn boxText(app: *App, a: Alloc, leaf: Str) !Str {
        var out = Io.Writer.Allocating.init(a);
        try app.box.read(leaf, &out.writer);
        return out.written();
    }
    fn change(app: *App, text: Str, begin: usize, end: usize, bytes: Str) !void {
        const q0 = @import("utf.zig").utflen(text[0..begin]);
        const q1 = q0 + @import("utf.zig").utflen(text[begin..end]);
        var address: [64]u8 = undefined;
        try app.box.write("addr", try std.fmt.bufPrint(&address, "#{d},#{d}", .{ q0, q1 }));
        try app.box.write("data", bytes);
    }
    fn mark(app: *App, a: Alloc, state: *State, enabled: bool) !void {
        if (state.marked == enabled) return;
        const text = try app.boxText(a, "body");
        const r = row(text, state.message.remote_id.?) orelse return error.MissingRow;
        if (std.mem.startsWith(u8, text[r.start..], deleted) != enabled)
            try app.change(text, r.start, if (enabled) r.start else r.start + deleted.len, if (enabled) deleted else "");
        state.marked = enabled;
        app.warned = false;
    }
    fn save(app: *App, a: Alloc, state: *State, target: Str, mode: enum { save, write }) !void {
        const dest = if (target.len == 0) "stored" else target;
        if (std.mem.findAny(u8, dest, "\r\n\t") != null) return error.BadMailboxName;
        const text = try app.boxText(a, "body");
        const id = state.message.remote_id.?;
        const r = row(text, id) orelse return error.MissingRow;
        const label: Str = if (mode == .save) "saved" else "wrote";
        const note = try std.fmt.allocPrint(a, "\t[{s}{s}{s}]", .{ label, if (target.len == 0) @as(Str, "") else " ", target });
        var cmd = Io.Writer.Allocating.init(a);
        try cmd.writer.print("{s} ", .{@tagName(mode)});
        try quote(&cmd.writer, dest);
        try cmd.writer.print(" {d}/", .{id});
        try app.control(cmd.written(), state.message);
        try app.change(text, r.first_end, r.first_end, note);
        for (app.states) |item| if (item.marked) return;
        try app.box.ctl("clean\n");
    }
    fn put(app: *App, a: Alloc) !void {
        var cmd = Io.Writer.Allocating.init(a);
        try cmd.writer.writeAll("delete ");
        try quote(&cmd.writer, app.mailbox_name);
        var pending = false;
        for (app.states) |state| {
            if (!state.marked) continue;
            if (state.opened) {
                pending = true;
                continue;
            }
            try cmd.writer.print(" {d}", .{state.message.remote_id.?});
        }
        const text = try app.boxText(a, "body");
        var remaining = Io.Writer.Allocating.init(a);
        var pos: usize = 0;
        while (pos < text.len) {
            const r = nextRow(text, pos);
            pos = r.end;
            if (r.id) |id| if (stateById(app.states, id)) |item| {
                if (item.marked and !item.opened) continue;
            };
            try remaining.writer.writeAll(text[r.start..r.end]);
        }
        try app.control(cmd.written(), null);
        for (app.states) |*state| {
            if (!state.marked or state.opened) continue;
            state.removed = true;
            state.marked = false;
        }
        if (!eq(text, remaining.written())) try app.change(text, 0, text.len, remaining.written());
        try app.box.write("addr", "#0");
        try app.box.ctl(if (pending) "dot=addr\n" else "clean\ndot=addr\n");
    }
    const Action = enum { handled, close, delegate };
    fn mailboxCommand(app: *App, a: Alloc, state: ?*State, text: Str, arg: Str) !Action {
        var words = mailbox.Fields{ .rest = try a.dupe(u8, text) };
        const verb = words.next() orelse return .delegate;
        const target = words.next() orelse arg;
        if (state) |item| {
            if (eq(verb, "Save") or eq(verb, "Write")) {
                try app.save(a, item, target, if (eq(verb, "Save")) .save else .write);
            } else if (eq(verb, "Delmesg")) {
                try app.mark(a, item, true);
                return .close;
            } else if (eq(verb, "UnDelmesg")) {
                try app.mark(a, item, false);
            } else return .delegate;
        } else if (eq(verb, "Delmesg")) {
            const selection = try app.boxText(a, "rdsel");
            var lines = std.mem.splitScalar(u8, selection, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 or !std.ascii.isDigit(line[0])) continue;
                const item = app.find(std.mem.sliceTo(line, '/')) orelse continue;
                if (target.len != 0) try app.save(a, item, target, .save);
                try app.mark(a, item, true);
            }
        } else if (eq(verb, "Get")) {
            try app.refresh(a, null);
        } else if (eq(verb, "Put")) {
            try app.put(a);
        } else return .delegate;
        return .handled;
    }
    fn open(app: *App, id: usize, raw: Str, marked: bool) Io.Cancelable!void {
        defer app.allocator.free(raw);
        defer {
            app.mutex.lockUncancelable(app.io);
            if (stateById(app.states, id)) |item| {
                if (eq(item.message.raw, raw)) {
                    item.opened = false;
                    item.window_id = null;
                }
            }
            app.mutex.unlock(app.io);
        }
        app.message(id, raw, marked) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("Mail: {s}\n", .{@errorName(err)});
        };
    }
    fn message(app: *App, id: usize, raw: Str, marked: bool) !void {
        var arena = std.heap.ArenaAllocator.init(app.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var parsed = try Message.parse(a, raw, 0);
        parsed.remote_id = id;
        const m = &parsed;
        const name = try std.fmt.allocPrint(a, "{s}{d}/", .{ app.name, m.remote_id.? });
        var content = Io.Writer.Allocating.init(a);
        const display = Display{
            .a = a,
            .out = &content.writer,
            .root = try std.fmt.allocPrint(a, "{s}/{s}/{d}/", .{ app.service, app.mailbox_name, id }),
            .home = app.env.get("home") orelse app.env.get("HOME") orelse app.env.get("USERPROFILE") orelse ".",
        };
        try display.render(m, "");
        var w: acme.Window = undefined;
        try app.window(&w, a, name, if (marked) "Q Reply all UnDelmesg Save " else "Q Reply all Delmesg Save ", content.written());
        defer w.close(app.io);
        {
            try app.mutex.lock(app.io);
            defer app.mutex.unlock(app.io);
            if (app.closing) {
                try w.ctl("del\n");
                return;
            }
            try app.children.put(app.allocator, w.id, {});
            if (stateById(app.states, id)) |item| {
                if (eq(item.message.raw, raw)) item.window_id = w.id;
            }
        }
        defer app.unregister(w.id);
        try app.serve(&w, m, null);
    }
    fn quoted(a: Alloc, msg: *const Message, selection: Str) !Str {
        var content = Io.Writer.Allocating.init(a);
        var body = selection;
        if (body.len == 0) {
            var part = msg;
            while (part.parts.items.len > 0) part = &part.parts.items[0];
            if (!std.mem.startsWith(u8, part.mime, "text/")) return "";
            try readBody(a, part, &content.writer);
            body = content.written();
        }
        body = std.mem.trim(u8, body, "\n");
        if (body.len == 0) return "";
        var result = Io.Writer.Allocating.init(a);
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            try result.writer.writeAll(if (line.len > 0 and line[0] == '>') ">" else "> ");
            try result.writer.writeAll(line);
            try result.writer.writeByte('\n');
        }
        return result.written();
    }

    fn draft(app: *App, a: Alloc, m: ?*const Message, cmd: Str, recipient: Str, attrs: []const plumb.Attribute, selection: Str) !void {
        const state = if (m) |msg| stateById(app.states, msg.remote_id.?) else null;
        const excerpt = if (cmd[0] == 'Q') try quoted(a, m.?, selection) else null;
        if (excerpt) |bytes| {
            if (state) |item| if (item.reply_id) |id| {
                if (app.children.contains(id)) {
                    var existing: acme.Window = undefined;
                    try existing.connect(app.io, app.address, app.user, id);
                    defer existing.close(app.io);
                    return existing.write("body", bytes);
                }
            };
        }
        const number = app.next.fetchAdd(1, .monotonic);
        const name = try std.fmt.allocPrint(a, "{s}{s}{d}", .{ app.name, cmd, number });
        var content = Io.Writer.Allocating.init(a);
        const out = &content.writer;
        if (m) |msg| {
            const reply = msg.field("reply-to");
            const all = std.mem.endsWith(u8, cmd, "all");
            const sender = msg.field("sender");
            const target = if (!all and reply.len != 0) reply else if (!all and sender.len != 0) sender else envelope(msg).from;
            if (!all or target.len != 0) try out.print("To: {s}\n", .{try mailbox.addresses(a, target, ", ")});
            if (all) {
                for ([_]Str{ "to", "cc" }, [_]Str{ "To", "CC" }) |key, label| {
                    if (msg.field(key).len == 0) continue;
                    try out.print("{s}: ", .{label});
                    try out.writeAll(try mailbox.addresses(a, msg.field(key), ", "));
                    try out.writeByte('\n');
                }
            }
            const subject = try mailbox.words(a, msg.field("subject"));
            if (subject.len > 0) try out.print("Subject: {s}{s}\n", .{ if (std.ascii.startsWithIgnoreCase(subject, "re:")) @as(Str, "") else "Re: ", subject });
            if (excerpt) |bytes| {
                try out.writeByte('\n');
                try out.writeAll(bytes);
            } else try out.print("Include: {s}{d}/raw\n\n", .{ app.name, msg.remote_id.? });
        } else {
            if (recipient.len > 0) try out.print("{s}\n", .{recipient});
            for (attrs) |attr| try out.print("{s}: {s}\n", .{ attr.name, attr.value });
            try out.writeAll("\n\n");
        }
        const w = try app.allocator.create(acme.Window);
        errdefer app.allocator.destroy(w);
        try app.window(w, a, name, "", content.written());
        errdefer w.close(app.io);
        if (m != null or recipient.len != 0) {
            try w.write("addr", "$");
            try w.ctl("dot=addr\nshow\n");
        }
        const owned = try app.allocator.dupe(u8, name);
        errdefer app.allocator.free(owned);
        const info = Draft{ .name = owned, .reply = if (m) |msg| msg.remote_id else null };
        try app.children.put(app.allocator, w.id, {});
        errdefer _ = app.children.remove(w.id);
        try app.group.concurrent(app.io, handleDraft, .{ app, w, info });
        if (state) |item| item.reply_id = w.id;
    }
    const Draft = struct { name: Str, reply: ?usize };
    fn handleDraft(app: *App, w: *acme.Window, info: Draft) Io.Cancelable!void {
        defer app.allocator.free(info.name);
        defer app.allocator.destroy(w);
        defer w.close(app.io);
        defer app.unregister(w.id);
        app.serve(w, null, info) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("Mail: {s}\n", .{@errorName(err)});
        };
    }
    fn post(app: *App, w: *acme.Window, draft_info: Draft) !void {
        var arena = std.heap.ArenaAllocator.init(app.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var snapshot = Io.Writer.Allocating.init(a);
        try w.read("body", &snapshot.writer);
        const source = if (draft_info.reply) |id| try std.fmt.allocPrint(a, "{s}{d}/", .{ app.name, id }) else null;
        const sent = @import("mailpost.zig").run(app.io, a, app.env, source, snapshot.written()) catch |err| {
            const why: Str = switch (err) {
                error.Canceled => return error.Canceled,
                error.DeliveryUnavailable => "delivery is unavailable",
                error.IncompleteHeaders => "missing blank line after headers",
                error.NoRecipients => "no recipients",
                error.InvalidHeader => "invalid header",
                else => "marshal failed",
            };
            return w.write("errors", try std.fmt.allocPrint(a, "Mail: {s}. Draft kept open.\n", .{why}));
        };
        // A local archiving failure must never invite a duplicate Post.
        if (app.outgoing) |path| sent.archive(app.io, a, app.env, app.user, path) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            try w.write("errors", "Mail: Post succeeded but the outgoing copy could not be saved\n");
        };
        var current = Io.Writer.Allocating.init(a);
        try w.read("body", &current.writer);
        if (eq(current.written(), snapshot.written())) {
            // The original winname prefixes relative draft names with the
            // mailbox path, even when they already include that path.
            try w.ctl(try std.fmt.allocPrint(a, "name {s}{s}-R\nclean\n", .{ app.name, draft_info.name }));
        } else try w.write("errors", "Mail: draft changed during Post. New edits kept.\n");
        const id = draft_info.reply orelse return;
        try app.mutex.lock(app.io);
        defer app.mutex.unlock(app.io);
        if (stateById(app.states, id) == null) return;
        const text = try app.boxText(a, "body");
        const r = row(text, id) orelse return;
        try app.change(text, r.first_end, r.first_end, "\t[replied]");
        for (app.states) |item| if (item.marked) return;
        try app.box.ctl("clean\n");
    }
    fn unregister(app: *App, id: u32) void {
        app.mutex.lockUncancelable(app.io);
        defer app.mutex.unlock(app.io);
        _ = app.children.remove(id);
    }

    // Each event reader owns its connection. Use a separate ctl fid for
    // Del so blocked readers see their window closing and release it.
    fn closeChildren(app: *App) !bool {
        var ok = true;
        for (app.states) |st| if (!st.removed and st.opened and st.window_id == null) return false;
        var it = app.children.keyIterator();
        while (it.next()) |id| {
            var child: acme.Window = undefined;
            child.connect(app.io, app.address, app.user, id.*) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                ok = false;
                continue;
            };
            defer child.close(app.io);
            child.session.client.quiet = true;
            child.ctl("del\n") catch |err| {
                if (err == error.Canceled) return error.Canceled;
                ok = false;
            };
        }
        return ok;
    }

    fn closeMailbox(app: *App, w: *acme.Window) !bool {
        if (!app.warned) for (app.states) |item| {
            if (item.marked) {
                try w.write("errors", "mail: mailbox not written\n");
                app.warned = true;
                return false;
            }
        };
        if (!try app.closeChildren()) return false;
        try w.ctl("delete\n");
        app.closing = true;
        return true;
    }

    fn serve(app: *App, w: *acme.Window, m: ?*const Message, info: ?Draft) anyerror!void {
        const composing = info != null;
        var events = try acme.Events.open(w);
        defer events.close();
        if (composing) {
            try w.ctl("cleartag\n");
            try w.write("tag", "fmt Look Post Undo");
        }
        while (events.next() catch |err| {
            if (err == error.Remote and eq(w.session.client.remote_error, "deleted window")) return;
            // Io.Reader reports a canceled socket read as ReadFailed when
            // closing the mailbox cancels its outstanding window readers.
            if (w.session.input.err) |cause| {
                if (err == error.ReadFailed and cause == error.Canceled) return error.Canceled;
            }
            return err;
        }) |e| {
            if (e.original.origin != 'M') continue;
            if (!composing) try app.mutex.lock(app.io);
            defer if (!composing) app.mutex.unlock(app.io);
            const text = std.mem.trim(u8, e.target().text.bytes(), " \t\r\n");
            const op = e.original.op;
            if (m != null and op == 'L') {
                var scratch = std.heap.ArenaAllocator.init(app.allocator);
                defer scratch.deinit();
                if (app.viewSelection(scratch.allocator(), m.?, text) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => blk: {
                        try w.write("errors", "Mail: could not plumb message part\n");
                        break :blk true;
                    },
                }) continue;
            }
            if (!composing and m == null and op == 'L') {
                var scratch = std.heap.ArenaAllocator.init(app.allocator);
                defer scratch.deinit();
                if (try app.look(scratch.allocator(), &e)) continue;
            }
            if (op == 'X' or op == 'x') {
                if (eq(text, "Del") or eq(text, "Delete")) {
                    if (m == null and !composing) {
                        if (try app.closeMailbox(w)) return;
                        continue;
                    }
                    w.ctl(if (eq(text, "Del")) "del\n" else "delete\n") catch continue;
                    return;
                }
                if (composing) {
                    if (eq(text, "Post")) {
                        try app.post(w, info.?);
                    } else try events.reply(&e);
                    continue;
                }
                var scratch = std.heap.ArenaAllocator.init(app.allocator);
                defer scratch.deinit();
                const arg = std.mem.trim(u8, e.arg.bytes(), " \t\r\n");
                if (eq(text, "Mail") or std.mem.startsWith(u8, text, "Mail ")) {
                    var recipient = mailbox.Fields{ .rest = try scratch.allocator().dupe(u8, text[4..]) };
                    try app.draft(scratch.allocator(), null, "Mail", recipient.next() orelse arg, &.{}, "");
                    continue;
                }
                const q = eq(text, "Q") or eq(text, "Q Reply") or eq(text, "Q Reply all");
                if (m != null and (eq(text, "Reply") or eq(text, "Reply all") or eq(text, "Replyall") or q)) {
                    const all = std.mem.endsWith(u8, text, "all") or eq(arg, "all") or eq(arg, "Reply all");
                    const cmd: Str = if (q) (if (all) "QReplyall" else "QReply") else if (all) "Replyall" else "Reply";
                    var selection = Io.Writer.Allocating.init(scratch.allocator());
                    if (q) try w.read("rdsel", &selection.writer);
                    try app.draft(scratch.allocator(), m, cmd, "", &.{}, selection.written());
                    continue;
                }
                const state = if (m) |msg| stateById(app.states, msg.remote_id.?) else null;
                if (m != null and (state == null or !eq(m.?.raw, state.?.message.raw))) {
                    try w.write("errors", "Mail: message is no longer in the mailbox\n");
                    continue;
                }
                const action = app.mailboxCommand(scratch.allocator(), state, text, arg) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    const why: Str = switch (err) {
                        error.MailboxChanged => "mailbox changed outside Mail, check marked messages",
                        error.BadMailboxName => "invalid mailbox name",
                        error.MissingRow => "message missing from mailbox menu",
                        error.CommandTooLong => "too many messages in one operation",
                        error.Remote => "mailbox service rejected request",
                        else => @errorName(err),
                    };
                    try w.write("errors", try std.fmt.allocPrint(scratch.allocator(), "Mail: {s}: {s}\n", .{ text, why }));
                    continue;
                };
                switch (action) {
                    .handled => continue,
                    .close => {
                        w.ctl("del\n") catch continue;
                        return;
                    },
                    .delegate => {},
                }
            }
            try events.reply(&e);
        }
    }
};

// A single existing directory names a mailbox already posted by upas/fs.
// An explicit path or alias asks the root ctl to post a new directory.
fn posted(io: Io, address: Str, user: Str, name: Str) !bool {
    var s: App.Session = undefined;
    try s.connect(io, address, user, "", false);
    defer s.close(io);
    s.client.quiet = true;
    s.client.walk(name) catch |err| switch (err) {
        error.Remote => return false,
        else => return err,
    };
    return true;
}
fn rootControl(s: *App.Session, io: Io, address: Str, user: Str) !void {
    try s.connect(io, address, user, "", false);
    errdefer s.close(io);
    try s.client.walk("ctl");
    try s.client.open(1);
}

pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, user: Str, args: []const [:0]const u8) !u8 {
    var service: Str = "mail";
    var outgoing: ?Str = null;
    var source: ?Str = null;
    var alias: ?Str = null;
    var short: u8 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const opt = args[i];
        if (eq(opt, "-s")) short = 1 else if (eq(opt, "-S")) short = 2 else if (eq(opt, "-n") or eq(opt, "-o")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (eq(opt, "-n")) service = args[i] else outgoing = args[i];
        } else {
            if (std.mem.startsWith(u8, opt, "-") or args.len - i > 2) return error.Usage;
            source = std.mem.trimEnd(u8, opt, "/");
            if (args.len - i == 2) alias = args[i + 1];
            break;
        }
    }
    const base = alias orelse if (source) |file| std.fs.path.basename(file) else "mbox";
    for ([_]Str{ service, base }) |part| if (!@import("post9p.zig").validName(part) or std.mem.findAny(u8, part, "\r\n!\t") != null) return error.BadServiceName;
    if (eq(base, "ctl")) return error.BadMailboxName;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    const mail_address = try std.fmt.allocPrint(a, "unix!{s}/{s}", .{ ns, service });
    var name = base;
    var lease: App.Session = undefined;
    var close: ?Str = null;
    defer if (close) |command| {
        lease.client.write(0, command) catch {};
        lease.close(io);
    };
    if (source) |file| {
        if (file.len == 0 or std.mem.findAny(u8, file, "\r\n!\t") != null) return error.BadMailboxName;
        if (alias != null or !eq(file, base) or !try posted(io, mail_address, user, name)) {
            var attempt: usize = 0;
            while (try posted(io, mail_address, user, name)) : (attempt += 1) {
                if (attempt == 9) return error.MailboxNameInUse;
                name = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, attempt });
            }
            var opening: App.Session = undefined;
            try rootControl(&opening, io, mail_address, user);
            defer opening.close(io);
            var command = Io.Writer.Allocating.init(a);
            try command.writer.writeAll("open ");
            try quote(&command.writer, file);
            try command.writer.writeByte(' ');
            try quote(&command.writer, name);
            if (command.written().len > opening.client.unit) return error.CommandTooLong;
            var ending = Io.Writer.Allocating.init(a);
            try ending.writer.writeAll("close ");
            try quote(&ending.writer, name);
            try opening.client.write(0, command.written());
            // Bind close to the newly published snapshot. An externally
            // closed and reopened name must not be removed by our cleanup.
            try rootControl(&lease, io, mail_address, user);
            close = ending.written();
        }
    }
    var app = App{
        .message_arena = .init(gpa),
        .env = env,
        .service = service,
        .outgoing = outgoing,
        .short = short,
        .io = io,
        .allocator = gpa,
        .address = try std.fmt.allocPrint(a, "unix!{s}/acme", .{ns}),
        .user = user,
        .name = try std.fmt.allocPrint(a, "Mail/{s}/", .{name}),
        .states = &.{},
        .mailbox_name = name,
        .plumber = try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns}),
        .mail_address = mail_address,
        .control_path = try std.fmt.allocPrint(a, "{s}/ctl", .{name}),
    };
    defer app.message_arena.deinit();
    defer app.children.deinit(gpa);
    // Subscribe before taking the initial snapshot, so deliveries during
    // the mailbox scan queue up at the plumber until the menu is ready.
    var subscriptions: [3]?*App.Session = @splat(null);
    const ports = [_]App.Port{ .showmail, .seemail, .sendmail };
    defer for (subscriptions) |entry| {
        if (entry) |s| s.close(io);
    };
    for (ports, &subscriptions) |port, *entry| {
        if (port == .sendmail and !eq(name, "mbox")) continue;
        const session = try a.create(App.Session);
        app.subscribe(session, port) catch |err| if (err == error.Canceled) return err else continue;
        entry.* = session;
    }
    // A read-only fixture may omit ctl. It can still be browsed.
    app.control("refresh", null) catch |err| if (err == error.Canceled) return err;
    const messages = try @import("nedmail.zig").remoteBox(io, app.message_arena.allocator(), env, user, service, name);
    app.states = try app.message_arena.allocator().alloc(App.State, messages.len);
    for (messages, app.states) |*message, *state| state.* = .{ .message = message };
    var content = Io.Writer.Allocating.init(a);
    const now = Io.Timestamp.now(io, .real).toSeconds();
    try listing(a, &content.writer, messages, short, calendar.Civil.localTime(io, null, now).year);
    var w: acme.Window = undefined;
    try app.window(&w, a, app.name, "Put Mail Delmesg ", content.written());
    defer w.close(io);
    try app.box.connect(io, app.address, user, w.id);
    defer app.box.close(io);
    defer app.group.cancel(io);
    for (ports, subscriptions) |port, entry| if (entry) |s| {
        try app.group.concurrent(io, App.receive, .{ &app, s, port });
    };
    try app.serve(&w, null, null);
    return 0;
}

test "Mail nested alternatives and attachment paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try Message.parse(a, "Content-Type: multipart/mixed; boundary=m\n\n--m\n" ++
        "Content-Type: multipart/alternative; boundary=z\n\n--z\nContent-Type: text/html\n\nhidden\n" ++
        "--z\nContent-Type: text/plain\n\nplain\n--z--\n" ++
        "--m\nContent-Type: image/png\nContent-Disposition: attachment; filename=\"../../a; echo\"\n\nprivate\n--m--\n", 0);
    var content = Io.Writer.Allocating.init(a);
    const display = Display{ .a = a, .out = &content.writer, .root = "mail/mbox/1/", .home = "/test" };
    try display.render(&m, "");
    try std.testing.expectEqualStrings("\n\n\n===> 1/2/ (text/plain) []\n\nplain\n===> 2/ (image/png) []\n\t9p read mail/mbox/1/2/body > '/test/a; echo'\n", content.written());
}

test "Mail displays mixed MIME as text and selectable attachment extraction commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try Message.parse(a, "From joe Mon Jan 02 01:02:03 UTC 2006\nFrom: New User <joe@example.invalid>\n" ++
        "To: test@example.invalid\nSubject: Demo 2\nContent-Type: multipart/mixed; boundary=m\n\n" ++
        "--m\nContent-Type: text/plain\n\nHello\n\n--m\nContent-Type: application/octet-stream; name=demo.bin\n\ndata\n--m--\n", 0);
    var content = Io.Writer.Allocating.init(a);
    const display = Display{ .a = a, .out = &content.writer, .root = "mail/mbox/2/", .home = "/test" };
    try display.render(&m, "");
    try std.testing.expectEqualStrings("From: joe@example.invalid\nDate: Mon Jan 02 01:02:03 UTC 2006\n" ++
        "To: test@example.invalid\nSubject: Demo 2\n\n\nHello\n\n===> 2/ (application/octet-stream) []\n" ++
        "\t9p read mail/mbox/2/2/body > /test/demo.bin\n", content.written());
}

test "Mail renders and quotes UTF-8 HTML using htmlfmt line breaks" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = try Message.parse(a, "Content-Type: text/html; charset=utf-8\n\n" ++
        "<title>omit</title><p>Café &amp; tea with one two three four five six seven eight nine.</p>" ++
        "<script>hidden</script><p>After<br>break</p>", 0);
    var content = Io.Writer.Allocating.init(a);
    const display = Display{ .a = a, .out = &content.writer, .root = "mail/mbox/1/", .home = "/test" };
    try display.render(&msg, "");
    try t.expectEqualStrings("\nCafé & tea with one two three four five six seven eight nine.\n\nAfter\nbreak\n", content.written());
    try t.expectEqualStrings("> Café & tea with one two three four five six seven eight nine.\n> \n> After\n> break\n", try App.quoted(a, &msg, ""));
    try t.expectEqualStrings("> selected &amp;\n", try App.quoted(a, &msg, "selected &amp;"));
}
