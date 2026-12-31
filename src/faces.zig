const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn entry(line: Str) ?struct { Str, Str } {
    if (line.len == 0 or line[0] == '#') return null;
    const end = std.mem.findAny(u8, line, " \t") orelse return null;
    if (end == 0) return null;
    return .{ line[0..end], std.mem.trim(u8, line[end..], " \t\r") };
}
fn translate(a: Alloc, domain: Str, source: Str) !Str {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const kv = entry(line) orelse continue;
        const expr = try std.mem.concat(a, u8, &.{ if (kv[0][0] == '^') "" else "^", kv[0], if (kv[0][kv[0].len - 1] == '$') "" else "$" });
        var re = try @import("regexp.zig").compile(a, expr, .{});
        defer re.deinit();
        if (try re.find(domain, 0) != null) return kv[1];
    }
    return domain;
}
const Database = struct {
    a: Alloc,
    io: Io,
    roots: [2]Str,
    default_domain: Str,
    fn init(io: Io, a: Alloc, env: *const Env) !Database {
        const home = env.get("HOME") orelse env.get("USERPROFILE") orelse ".";
        const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
        return .{ .io = io, .a = a, .roots = .{ try std.fs.path.join(a, &.{ home, "lib", "face" }), try std.fs.path.join(a, &.{ root, "face" }) }, .default_domain = env.get("facedom") orelse "astro" };
    }
    fn directory(db: Database, path: Str, domain: Str, user: Str, depth: usize) anyerror!?Str {
        if (depth > 32) return error.FaceNesting;
        const dir = Io.Dir.cwd().openDir(db.io, path, .{ .iterate = true }) catch return null;
        defer dir.close(db.io);
        const list = dir.readFileAlloc(db.io, ".machinelist", db.a, .unlimited) catch "";
        const dom = try translate(db.a, domain, list);
        if (dir.readFileAlloc(db.io, ".dict", db.a, .unlimited)) |source| {
            const key = try std.mem.concat(db.a, u8, &.{ dom, "/", user });
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                const kv = entry(line) orelse continue;
                if (eq(kv[0], key)) return try std.fs.path.join(db.a, &.{ path, kv[1] });
            }
            return null;
        } else |_| {}
        var it = dir.iterate();
        while (try it.next(db.io)) |e| {
            if (e.kind != .directory or std.mem.startsWith(u8, e.name, "48x48x")) continue;
            if (try db.directory(try std.fs.path.join(db.a, &.{ path, e.name }), dom, user, depth + 1)) |file| return file;
        }
        for ([_]Str{ "48x48x8", "48x48x4", "48x48x2", "48x48x1" }) |name| {
            if (try db.directory(try std.fs.path.join(db.a, &.{ path, name }), dom, user, depth + 1)) |file| return file;
        }
        return null;
    }
    fn lookup(db: Database, domain: Str, user: Str) !?Str {
        var d = domain;
        while (d.len != 0) {
            for (db.roots) |root| if (try db.directory(root, d, user, 0)) |file| return file;
            d = (std.mem.cutScalar(u8, d, '.') orelse break)[1];
        }
        return null;
    }
    fn find(db: Database, domain: Str, user: Str) !?Str {
        const d = if (domain.len != 0) domain else db.default_domain;
        if (try db.lookup(d, user)) |file| return file;
        if (try db.lookup(d, "unknown")) |file| return file;
        return if (eq(d, db.default_domain)) null else try db.lookup("unknown", "unknown");
    }
};
pub fn dblook(io: Io, gpa: Alloc, env: *const Env, args: Args, out: *Io.Writer) !u8 {
    if (args.len != 2) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const db = try Database.init(io, arena.allocator(), env);
    try out.print("{s}\n", .{try db.find(args[1], args[0]) orelse "<nil>"});
    return 0;
}
test "machine aliases are anchored before dictionary lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "test\\.example local\n.*\\.example other\n";
    try std.testing.expectEqualStrings("local", try translate(arena.allocator(), "test.example", data));
    try std.testing.expectEqualStrings("other", try translate(arena.allocator(), "other.example", data));
    try std.testing.expectEqualStrings("test.example.com", try translate(arena.allocator(), "test.example.com", data));
}

const Raster = @import("raster.zig").Raster;
const Message = @import("mailbox.zig").Message;

fn bitmap(a: Alloc, bytes: Str) !mem.Image {
    if (!std.mem.startsWith(u8, bytes, "0x")) {
        var r = Io.Reader.fixed(bytes);
        var im = try mem.readmemimage(a, &r);
        if (draw.Dx(im.r) != 48 or draw.Dy(im.r) != 48) {
            im.deinit();
            return error.BadFace;
        }
        return im;
    }
    var im = try mem.Image.init(a, draw.Rect(0, 0, 48, 48), if (bytes.len > 10 and bytes[10] == ',') draw.GREY2 else draw.GREY1);
    errdefer im.deinit();
    var words = std.mem.tokenizeAny(u8, bytes, " ,\r\t\n");
    var i: usize = 0;
    while (words.next()) |token| {
        if (!std.mem.startsWith(u8, token, "0x") or token.len % 2 != 0) return error.BadFace;
        var j: usize = 2;
        while (j < token.len) : (j += 2) {
            if (i >= im.data.len) return error.BadFace;
            im.data[i] = ~try std.fmt.parseInt(u8, token[j .. j + 2], 16);
            i += 1;
        }
    }
    if (i != im.data.len) return error.BadFace;
    return im;
}
fn label(r: *Raster, x: i32, y: i32, s: Str) !void {
    var buf: [8]u8 = undefined;
    var n: usize = 0;
    var rest = s;
    while (n < buf.len) : (n += 1) {
        const rune = @import("utf.zig").decode(rest) orelse break;
        buf[n] = if (rune.value < 128) @intCast(rune.value) else '?';
        rest = rest[rune.width..];
    }
    var px = x + 24 - @as(i32, @intCast(n)) * 3;
    for (buf[0..n]) |c| {
        try r.glyph(&.{c}, "R", 11, px * 10, y * 10);
        px += 6;
    }
}
fn address(m: *const Message) Str {
    const from = m.field("from");
    if (std.mem.cutScalar(u8, from, '<')) |v| return std.mem.sliceTo(v[1], '>');
    if (from.len != 0) return std.mem.sliceTo(from, ' ');
    if (m.unixheader.len > 5) return std.mem.sliceTo(m.unixheader[5..], ' ');
    return "unknown";
}
// Retain only the metadata drawn by faces. Releasing an entry on deletion
// also releases the strings borrowed from the original plumber frame.
const Face = struct {
    arena: std.heap.ArenaAllocator,
    sender: Str,
    date: Str,
    subject: Str,
    show: Str,
    digest: Str,
    fn init(gpa: Alloc, raw: Str, date: Str, subject: Str, show: Str, digest: Str) !Face {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const mailbox = @import("mailbox.zig");
        var fields = mailbox.Fields{ .rest = try a.dupe(u8, raw) };
        const first = fields.next() orelse "???";
        const sender = if (std.mem.findScalar(u8, raw, '<') != null) try mailbox.addresses(a, raw, ", ") else fields.next() orelse first;
        const lower = try std.ascii.allocLowerString(a, sender);
        const name = if (std.mem.cutScalar(u8, lower, '!')) |split| try std.fmt.allocPrint(a, "{s}@{s}", .{ split[1], split[0] }) else lower;
        const timestamp = try a.dupe(u8, date);
        const title = try a.dupe(u8, subject);
        const source = try a.dupe(u8, show);
        const key = try a.dupe(u8, digest);
        return .{ .arena = arena, .sender = name, .date = timestamp, .subject = title, .show = source, .digest = key };
    }
};

const Inbox = struct {
    io: Io,
    gpa: Alloc,
    session: @import("client.zig").Session = undefined,
    mutex: Io.Mutex = .init,
    pending: std.ArrayList(u8) = .empty,

    fn start(in: *Inbox, a: Alloc, user: Str, env: *const Env) !Io.Future(Io.Cancelable!void) {
        const ns = try @import("namespace.zig").getns(in.io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
        try in.session.connect(in.io, try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns}), user, "", false);
        errdefer in.session.close(in.io);
        in.session.client.quiet = true;
        try in.session.client.walk("seemail");
        try in.session.client.open(0);
        return in.io.concurrent(receive, .{in});
    }
    fn receive(in: *Inbox) Io.Cancelable!void {
        var offset: u64 = 0;
        while (true) {
            const data = in.session.client.read(offset) catch return;
            if (data.len == 0) return;
            offset += data.len;
            try in.mutex.lock(in.io);
            defer in.mutex.unlock(in.io);
            if (in.pending.items.len + data.len > 1024 * 1024) return;
            in.pending.appendSlice(in.gpa, data) catch return;
        }
    }
    fn collect(in: *Inbox, faces: *std.ArrayList(Face), boxes: []const Str, history: bool) !bool {
        try in.mutex.lock(in.io);
        defer in.mutex.unlock(in.io);
        var rest: Str = in.pending.items;
        var changed = false;
        while (rest.len != 0) {
            var arena = std.heap.ArenaAllocator.init(in.gpa);
            defer arena.deinit();
            const msg = @import("plumb.zig").Message.unpack(arena.allocator(), &rest) catch |err| {
                if (err != error.Incomplete) rest = "";
                break;
            };
            if (try in.update(faces, boxes, history, msg)) changed = true;
        }
        if (rest.len != in.pending.items.len) {
            std.mem.copyForwards(u8, in.pending.items[0..rest.len], rest);
            in.pending.shrinkRetainingCapacity(rest.len);
        }
        return changed;
    }
    fn update(in: *Inbox, faces: *std.ArrayList(Face), boxes: []const Str, history: bool, msg: @import("plumb.zig").Message) !bool {
        const show = if (std.mem.startsWith(u8, msg.data, "Mail/")) msg.data[5..] else if (std.mem.startsWith(u8, msg.data, "/mail/fs/")) msg.data[9..] else return false;
        if (std.mem.findAny(u8, show, "\x00\r\n") != null) return false;
        const parts = std.mem.cutScalar(u8, show, '/') orelse return false;
        if (parts[0].len == 0 or parts[1].len == 0 or std.mem.findScalar(u8, parts[1], '/') != null) return false;
        const kind = msg.lookup("mailtype") orelse return false;
        const digest = msg.lookup("digest") orelse "";
        if (std.mem.findAny(u8, digest, "\x00\r\n \t") != null) return false;
        if (eq(kind, "delete")) {
            for (faces.items, 0..) |*item, i| {
                if (!(if (digest.len != 0) eq(digest, item.digest) else eq(show, item.show))) continue;
                if (history) item.show = "" else {
                    var old = faces.orderedRemove(i);
                    old.arena.deinit();
                }
                return true;
            }
            return false;
        }
        if (!eq(kind, "new")) return false;
        for (boxes) |filter| {
            if (eq(filter, parts[0])) break;
        } else return false;
        if (digest.len > 0) for (faces.items) |item| {
            if (eq(digest, item.digest)) return false;
        };
        const sender = msg.lookup("sender") orelse "???";
        try faces.ensureUnusedCapacity(in.gpa, 1);
        faces.insertAssumeCapacity(0, try Face.init(in.gpa, sender, msg.lookup("date") orelse "", "", show, digest));
        return true;
    }
};

fn paint(db: Database, r: *Raster, m: *const Face, x: i32, y: i32) !void {
    const addr = m.sender;
    const pair = std.mem.cutScalar(u8, addr, '@') orelse .{ addr, db.default_domain };
    const image = if (try db.find(pair[1], pair[0])) |path| blk: {
        if (Io.Dir.cwd().readFileAlloc(db.io, path, db.a, .unlimited)) |data| break :blk try bitmap(db.a, data) else |_| {}
        break :blk null;
    } else null;
    const icon = image orelse try bitmap(db.a, @embedFile("face/48x48x2/u/unknown.1"));
    for (0..48) |j| for (0..48) |i| {
        const offset = draw.Pt(@intCast(i), @intCast(j));
        const color = icon.rgba(draw.addpt(icon.r.min, offset));
        r.image.put(draw.addpt(draw.Pt(x, y), offset), mem.encode(draw.GREY8, color));
    };
    try label(r, x, y + 60, pair[0]);
    var time: Str = "";
    var tokens = std.mem.tokenizeAny(u8, m.date, " \t\n");
    while (tokens.next()) |tok| if (tok.len >= 5 and tok[2] == ':') {
        time = tok[0..5];
        break;
    };
    try label(r, x, y + 74, if (time.len > 0) time else pair[1]);
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, user: Str, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try Database.init(io, a, env);
    var width: i32 = 540;
    var height: i32 = 168;
    var boxes: std.ArrayList(Str) = .empty;
    var history = false;
    var initload = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-i")) initload = true else if (eq(arg, "-h")) history = true else if (eq(arg, "-m") or eq(arg, "-W")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (eq(arg, "-m")) try boxes.append(a, args[i]) else {
                const dims = std.mem.cutScalar(u8, args[i], 'x') orelse return error.Usage;
                width = try std.fmt.parseInt(i32, dims[0], 10);
                height = try std.fmt.parseInt(i32, dims[1], 10);
            }
        } else return error.Usage;
    }
    if (width < 54 or height < 84 or width > 8192 or height > 8192) return error.InvalidSize;
    var screen = try Raster.init(gpa, width, height, 72);
    defer screen.deinit();
    if (boxes.items.len == 0) try boxes.append(a, "mbox");
    var messages: std.ArrayList(Face) = .empty;
    defer {
        for (messages.items) |*face| face.arena.deinit();
        messages.deinit(gpa);
    }
    var cols: usize = @intCast(@divTrunc(width, 54));
    var count = cols * @as(usize, @intCast(@divTrunc(height, 84)));
    const interactive = @import("window.zig").enabled(env);
    var inbox = Inbox{ .io = io, .gpa = gpa };
    var task: ?Io.Future(Io.Cancelable!void) = if (interactive) inbox.start(a, user, env) catch |err| if (err == error.Canceled) return err else null else null;
    defer if (task) |*worker| {
        worker.cancel(io) catch {};
        inbox.session.close(io);
        inbox.pending.deinit(gpa);
    };
    for (boxes.items) |path| {
        var loaded = std.heap.ArenaAllocator.init(gpa);
        defer loaded.deinit();
        const temp = loaded.allocator();
        const local = if (eq(path, "mbox")) false else if (Io.Dir.cwd().statFile(io, path, .{})) |_| true else |_| false;
        if (!local and !initload) continue;
        const msgs = if (local) try @import("mailbox.zig").mbox(temp, try @import("mail.zig").load(io, temp, env, path)) else try @import("nedmail.zig").remoteBox(io, temp, env, user, "mail", path);
        var n = msgs.len;
        while (n > 0 and (interactive or messages.items.len < count)) {
            n -= 1;
            const m = &msgs[n];
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(m.raw, &digest, .{});
            const show = if (m.remote_id) |id| try std.fmt.allocPrint(temp, "{s}/{d}", .{ path, id }) else "";
            const date = if (m.field("date").len != 0) m.field("date") else m.unixheader;
            try messages.ensureUnusedCapacity(gpa, 1);
            messages.appendAssumeCapacity(try Face.init(gpa, address(m), date, m.field("subject"), show, &std.fmt.bytesToHex(digest, .lower)));
        }
    }
    if (!interactive) {
        try sheet(gpa, db, &screen, messages.items, cols);
        try mem.writememimage(screen.image, out);
        return 0;
    }
    var win: @import("window.zig").Window = undefined;
    try win.openResizable(io, gpa, env, "faces", @intCast(width), @intCast(height));
    defer win.close();
    var frame = try mem.Image.init(gpa, screen.image.r, draw.XRGB32);
    defer frame.deinit();
    var first: usize = 0;
    var buttons: u32 = 0;
    var dirty = true;
    while (true) {
        if (task != null and try inbox.collect(&messages, boxes.items, history)) {
            first = 0;
            dirty = true;
        }
        if (win.takeResize()) |size| {
            var resized = try Raster.init(gpa, size.w, size.h, 72);
            errdefer resized.deinit();
            const replacement = try mem.Image.init(gpa, resized.image.r, draw.XRGB32);
            frame.deinit();
            frame = replacement;
            screen.deinit();
            screen = resized;
            cols = size.w / 54;
            count = cols * (size.h / 84);
            first = @min(first, messages.items.len -| count);
            dirty = true;
        }
        if (dirty) {
            try sheet(gpa, db, &screen, messages.items[first..@min(first + count, messages.items.len)], cols);
            try mem.memimagedraw(frame, frame.r, screen.image, draw.ZP, null, draw.ZP, .S);
            try win.present(frame);
            dirty = false;
        }
        if (task != null and !try win.waitEvent(75)) continue;
        const old = first;
        const last = messages.items.len -| count;
        switch (try win.event()) {
            .close => return 0,
            .expose => try win.present(frame),
            .ignored => {},
            .key => |k| switch (k) {
                'q', 27, 127, 3 => return 0,
                0xf00d => first = 0,
                0xf018 => first = last,
                0xf00f => first -|= count,
                0xf013, ' ' => first = @min(last, first + count),
                0xf00e, 0xf011, 'k' => first -|= cols,
                0x80, 0xf012, 'j' => first = @min(last, first + cols),
                else => {},
            },
            .mouse => |mouse| {
                const pressed = mouse.buttons & ~buttons;
                buttons = mouse.buttons;
                if (pressed == 8) first -|= cols;
                if (pressed == 16) first = @min(last, first + cols);
                if (pressed == 1 and history) {
                    for (messages.items) |*face| face.arena.deinit();
                    messages.clearRetainingCapacity();
                    first = 0;
                    dirty = true;
                    try win.label("faces");
                }
                if (pressed == 4 and mouse.x >= 0 and mouse.y >= 0) {
                    const col: usize = @intCast(@divTrunc(mouse.x, 54));
                    const row: usize = @intCast(@divTrunc(mouse.y, 84));
                    const n = first + row * cols + col;
                    if (col >= cols or n >= first + count or n >= messages.items.len) continue;
                    const m = &messages.items[n];
                    var scratch = std.heap.ArenaAllocator.init(gpa);
                    defer scratch.deinit();
                    const temp = scratch.allocator();
                    try win.label(try std.fmt.allocPrint(temp, "faces - {s} - {s}", .{ m.sender, m.subject }));
                    if (m.show.len > 0) {
                        const path = try std.fmt.allocPrintSentinel(temp, "Mail/{s}", .{m.show}, 0);
                        const attr = try std.fmt.allocPrintSentinel(temp, "digest={s}", .{m.digest}, 0);
                        const argv: Args = if (m.digest.len != 0) &.{ "-s", "faces", "-d", "showmail", "-w", "/", "-a", attr, path } else &.{ "-s", "faces", "-d", "showmail", "-w", "/", path };
                        _ = @import("plumb.zig").run(io, gpa, user, env, argv) catch |err| {
                            std.debug.print("faces: showmail: {s}\n", .{@errorName(err)});
                            continue;
                        };
                    }
                }
            },
        }
        dirty = dirty or old != first;
    }
}
fn sheet(gpa: Alloc, db: Database, screen: *Raster, messages: []const Face, cols: usize) !void {
    @memset(screen.image.data, 255);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var lookup = db;
    lookup.a = scratch.allocator();
    for (messages, 0..) |*m, index| {
        try paint(lookup, screen, m, @intCast(3 + 54 * (index % cols)), @intCast(3 + 84 * (index / cols)));
        _ = scratch.reset(.retain_capacity);
    }
}
test "decode the pinned two-bit unknown face as a grayscale mask" {
    var im = try bitmap(std.testing.allocator, @embedFile("face/48x48x2/u/unknown.1"));
    defer im.deinit();
    try std.testing.expectEqual(2, im.depth);
    try std.testing.expectEqual(3, im.pixel(draw.ZP));
    try std.testing.expect(std.mem.min(u8, im.data) < 255);
}
