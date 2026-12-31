// Acme Mail reads a numbered upas/fs mailbox through the existing 9P client.
const std = @import("std");
const acme = @import("acme.zig");
const mailbox = @import("mailbox.zig");
const calendar = @import("calendar.zig");
const Message = mailbox.Message;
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
fn addresses(out: *Io.Writer, raw: Str) !void {
    var list = std.mem.tokenizeScalar(u8, raw, ',');
    var sep: Str = "";
    while (list.next()) |item| {
        const address = if (std.mem.cutScalar(u8, item, '<')) |part| std.mem.sliceTo(part[1], '>') else item;
        try out.print("{s}{s}", .{ sep, std.mem.trim(u8, address, " \t") });
        sep = ", ";
    }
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
fn render(a: Alloc, out: *Io.Writer, m: *const Message) !void {
    const meta = envelope(m);
    if (meta.from.len != 0) {
        try out.writeAll("From: ");
        try addresses(out, meta.from);
        try out.writeByte('\n');
    }
    if (meta.date.len > 0) try out.print("Date: {s}\n", .{meta.date});
    for ([_]Str{ "to", "cc" }, [_]Str{ "To", "CC" }) |key, label| {
        if (m.field(key).len == 0) continue;
        try out.print("{s}: ", .{label});
        try addresses(out, m.field(key));
        try out.writeByte('\n');
    }
    if (m.field("subject").len > 0) try out.print("Subject: {s}\n", .{try mailbox.words(a, m.field("subject"))});
    try out.writeByte('\n');
    try m.text(out);
}

const App = struct {
    io: Io,
    allocator: Alloc,
    address: Str,
    user: Str,
    name: Str,
    messages: []Message,
    next: std.atomic.Value(u32) = .init(1),
    group: Io.Group = .init,

    fn window(app: *App, w: *acme.Window, a: Alloc, name: Str, tag: Str, body: Str) !void {
        try w.connect(app.io, app.address, app.user, null);
        errdefer w.close(app.io);
        errdefer w.ctl("delete\n") catch {};
        try w.ctl(try std.fmt.allocPrint(a, "name {s}\n", .{name}));
        if (tag.len != 0) try w.write("tag", tag);
        if (body.len > 0) try w.write("body", body);
        try w.ctl("clean\n");
        try w.write("addr", "#0");
        try w.ctl("dot=addr\nshow\n");
    }
    fn find(app: *App, text: Str) ?*const Message {
        const path = if (std.mem.startsWith(u8, text, app.name)) text[app.name.len..] else text;
        const id = std.fmt.parseInt(usize, std.mem.trimEnd(u8, path, "/"), 10) catch return null;
        for (app.messages) |*m| if (m.remote_id == id) return m;
        return null;
    }
    fn open(app: *App, m: *const Message) Io.Cancelable!void {
        app.message(m) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("Mail: {s}\n", .{@errorName(err)});
        };
    }
    fn message(app: *App, m: *const Message) !void {
        var arena = std.heap.ArenaAllocator.init(app.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const name = try std.fmt.allocPrint(a, "{s}{d}/", .{ app.name, m.remote_id.? });
        var content = Io.Writer.Allocating.init(a);
        try render(a, &content.writer, m);
        var w: acme.Window = undefined;
        try app.window(&w, a, name, "Q Reply all Delmesg Save ", content.written());
        defer w.close(app.io);
        try app.serve(&w, m, false);
    }
    fn draft(app: *App, a: Alloc, m: ?*const Message, cmd: Str, recipient: Str) !void {
        const number = app.next.fetchAdd(1, .monotonic);
        const name = try std.fmt.allocPrint(a, "{s}{s}{d}", .{ app.name, cmd, number });
        var content = Io.Writer.Allocating.init(a);
        const out = &content.writer;
        if (m) |msg| {
            const reply = msg.field("reply-to");
            const all = std.mem.endsWith(u8, cmd, "all");
            try out.writeAll("To: ");
            try addresses(out, if (!all and reply.len > 0) reply else envelope(msg).from);
            try out.writeByte('\n');
            if (all) {
                for ([_]Str{ "to", "cc" }, [_]Str{ "To", "CC" }) |key, label| {
                    if (msg.field(key).len == 0) continue;
                    try out.print("{s}: ", .{label});
                    try addresses(out, msg.field(key));
                    try out.writeByte('\n');
                }
            }
            const subject = try mailbox.words(a, msg.field("subject"));
            if (subject.len > 0) try out.print("Subject: {s}{s}\n", .{ if (std.ascii.startsWithIgnoreCase(subject, "re:")) @as(Str, "") else "Re: ", subject });
            if (cmd[0] == 'Q') {
                try out.writeByte('\n');
                var body = Io.Writer.Allocating.init(a);
                try msg.text(&body.writer);
                var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, body.written(), "\n"), '\n');
                while (lines.next()) |line| try out.print("> {s}\n", .{line});
            } else try out.print("Include: {s}{d}/raw\n\n", .{ app.name, msg.remote_id.? });
        } else {
            if (recipient.len > 0) try out.print("{s}\n", .{recipient});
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
        try app.group.concurrent(app.io, handleDraft, .{ app, w });
    }
    fn handleDraft(app: *App, w: *acme.Window) Io.Cancelable!void {
        defer app.allocator.destroy(w);
        defer w.close(app.io);
        app.serve(w, null, true) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.debug.print("Mail: {s}\n", .{@errorName(err)});
        };
    }
    fn serve(app: *App, w: *acme.Window, m: ?*const Message, composing: bool) anyerror!void {
        var events = try acme.Events.open(w);
        defer events.close();
        if (composing) {
            try w.ctl("cleartag\n");
            try w.write("tag", "fmt Look Post Undo");
        }
        while (try events.next()) |e| {
            if (e.original.origin != 'M') continue;
            const text = std.mem.trim(u8, e.target().text.bytes(), " \t\r\n");
            const op = e.original.op;
            if (!composing and m == null and op == 'L') {
                if (app.find(text)) |target| {
                    try app.group.concurrent(app.io, open, .{ app, target });
                    continue;
                }
            }
            if (op == 'X' or op == 'x') {
                if (eq(text, "Del") or eq(text, "Delete")) {
                    w.ctl(if (composing and eq(text, "Del")) "del\n" else "delete\n") catch continue;
                    return;
                }
                if (composing) {
                    if (eq(text, "Post")) {
                        try w.write("errors", "Mail: delivery is unavailable. Draft kept open.\n");
                    } else try events.reply(&e);
                    continue;
                }
                var scratch = std.heap.ArenaAllocator.init(app.allocator);
                defer scratch.deinit();
                const arg = std.mem.trim(u8, e.arg.bytes(), " \t\r\n");
                if (eq(text, "Mail")) {
                    try app.draft(scratch.allocator(), null, "Mail", arg);
                    continue;
                }
                if (m != null and (eq(text, "Reply") or eq(text, "Reply all") or eq(text, "Replyall") or eq(text, "Q"))) {
                    const cmd: Str = if (eq(text, "Q")) "QReply" else if (!eq(text, "Reply") or eq(arg, "all")) "Replyall" else "Reply";
                    try app.draft(scratch.allocator(), m, cmd, "");
                    continue;
                }
                if (eq(text, "Delmesg") or eq(text, "Save") or eq(text, "Put")) {
                    try w.write("errors", "Mail: mailbox updates are unavailable for this read-only snapshot\n");
                    continue;
                }
            }
            try events.reply(&e);
        }
    }
};

pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, user: Str, args: []const [:0]const u8) !u8 {
    var service: Str = "mail";
    var name: Str = "mbox";
    var short: u8 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const opt = args[i];
        if (eq(opt, "-s")) short = 1 else if (eq(opt, "-S")) short = 2 else if (eq(opt, "-n")) {
            i += 1;
            if (i == args.len) return error.Usage;
            service = args[i];
        } else if (i + 1 == args.len and !std.mem.startsWith(u8, opt, "-")) name = opt else return error.Usage;
    }
    for ([_]Str{ service, name }) |part| if (!@import("post9p.zig").validName(part) or std.mem.findAny(u8, part, "\r\n!") != null) return error.BadServiceName;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    var app = App{ .io = io, .allocator = gpa, .address = try std.fmt.allocPrint(a, "unix!{s}/acme", .{ns}), .user = user, .name = try std.fmt.allocPrint(a, "Mail/{s}/", .{name}), .messages = try @import("nedmail.zig").remoteBox(io, a, env, user, service, name) };
    defer app.group.cancel(io);
    var content = Io.Writer.Allocating.init(a);
    const now = Io.Timestamp.now(io, .real).toSeconds();
    try listing(a, &content.writer, app.messages, short, calendar.Civil.localTime(io, null, now).year);
    var w: acme.Window = undefined;
    try app.window(&w, a, app.name, "Put Mail Delmesg ", content.written());
    defer w.close(io);
    try app.serve(&w, null, false);
    return 0;
}
