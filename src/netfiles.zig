// Acme client for /n/<service>/ paths posted in the user's 9P namespace.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const sftp = @import("netfilesftp.zig");
const client = @import("client.zig");
const acme = @import("acme.zig");
const Message = @import("plumb.zig").Message;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Target = struct {
    name: Str,
    service: Str,
    path: Str,
    addr: Str,

    fn parse(a: Alloc, base: Str, text: Str, address: ?Str) !Target {
        if (text.len == 0 or text.len >= 1024 or std.mem.findAny(u8, text, "\x00\r\n") != null) return error.BadName;
        const parts = std.mem.cutScalar(u8, text, ':') orelse .{ text, "" };
        const prefix = if (std.mem.startsWith(u8, text, "/")) "" else if (parts[0].len == 0) base else base[0 .. (std.mem.findScalarLast(u8, base, '/') orelse return error.BadName) + 1];
        const raw = try std.mem.concat(a, u8, &.{ prefix, parts[0] });
        if (!std.mem.startsWith(u8, raw, "/n/")) return error.BadName;
        var it = std.mem.tokenizeScalar(u8, raw[3..], '/');
        const service = it.next() orelse return error.BadName;
        if (eq(service, ".") or eq(service, "..") or std.mem.findAny(u8, service, "\\!") != null) return error.BadName;
        var clean: std.ArrayList(u8) = .empty;
        try clean.appendSlice(a, "/n/");
        try clean.appendSlice(a, service);
        const root = clean.items.len;
        while (it.next()) |part| {
            if (eq(part, ".")) continue;
            if (eq(part, "..")) {
                if (clean.items.len == root) return error.BadName;
                clean.shrinkRetainingCapacity(std.mem.findScalarLast(u8, clean.items, '/').?);
            } else {
                try clean.append(a, '/');
                try clean.appendSlice(a, part);
            }
        }
        return .{ .name = clean.items, .service = service, .path = if (clean.items.len == root) "/" else clean.items[root..], .addr = address orelse parts[1] };
    }
};

fn tagPath(tag: Str, current: Str) !Str {
    const bar = std.mem.find(u8, tag, " |") orelse return error.BadName;
    const end = std.mem.findLast(u8, tag[0 .. bar + 1], " Del ") orelse return error.BadName;
    const name = tag[0..end];
    if (!eq(name, current) and std.mem.find(u8, tag[bar + 2 ..], " Del ") != null) return error.BadName;
    return name;
}

fn currentPath(a: Alloc, w: *acme.Window, current: Str) !Str {
    var tag = Io.Writer.Allocating.init(a);
    try w.read("tag", &tag.writer);
    return tagPath(tag.written(), current);
}

fn select(w: *acme.Window, addr: Str) !void {
    if (addr.len != 0) {
        // doplumb still shows the window when Acme rejects an address.
        w.addr(addr) catch |err| switch (err) {
            error.Remote => return w.ctl("show\n"),
            else => return err,
        };
        try w.ctl("dot=addr\n");
    }
    try w.ctl("show\n");
}

// Netfiles expandarg uses Acme's own rune addresses. Extend a body
// click to whitespace, preserving an explicit selection and the dot.
// Tag clicks have no xdata counterpart, so use Acme's text directly.
fn expandArg(a: Alloc, w: *acme.Window, event: *const acme.Event) !Str {
    const e = event.target();
    if (e.op == 'l') return e.text.bytes();
    try w.addr(",");
    try w.ctl("addr=dot\n");
    const dot = try w.readAddr();
    const click = event.original.q0 == event.original.q1;
    const expand = click and e.q0 != e.q1 and (e.q0 != dot.q0 or e.q1 != dot.q1);
    var buf: [96]u8 = undefined;
    const expr = if (expand)
        try std.fmt.bufPrint(&buf, "#{d}+#1-/[^ \t\\n]*/,#{d}-#1+/[^ \t\\n]*/", .{ e.q0, e.q1 })
    else
        try std.fmt.bufPrint(&buf, "#{d},#{d}", .{ e.q0, e.q1 });
    try w.addr(expr);
    // Reject an oversized selection before fetching its body. Target.parse
    // also checks the byte count after decoding Acme's rune range.
    const range = try w.readAddr();
    if (range.q1 -| range.q0 >= 1024) return error.BadName;
    var text = Io.Writer.Allocating.init(a);
    try w.read("xdata", &text.writer);
    return text.written();
}

const Buffer = struct { name: Str, body: Str };

const Debug = enum { off, minimal, chatty };

const App = struct {
    io: Io,
    a: Alloc,
    user: Str,
    ns: Str,
    env: *const std.process.Environ.Map,
    acme_addr: Str,
    debug: Debug,
    debug_mutex: Io.Mutex = .init,
    workers: Io.Group = .init,
    mutex: Io.Mutex = .init,
    windows: std.AutoHashMapUnmanaged(u32, void) = .empty,

    // All windows share the debug level. Serialize changes and output
    // independently of the registry lock used during file transfers.
    fn debugEvent(app: *App, event: *const acme.Event) bool {
        app.debug_mutex.lockUncancelable(app.io);
        defer app.debug_mutex.unlock(app.io);
        const e = event.original;
        var buf: [4096]u8 = undefined;
        if (app.debug == .chatty and e.origin != 'K') {
            const line = std.fmt.bufPrint(&buf, "acme {f}\n", .{event}) catch unreachable;
            Io.File.stdout().writeStreamingAll(app.io, line) catch {};
        }
        if (e.origin != 'M' or (e.op != 'x' and e.op != 'X') or !eq(event.target().text.bytes(), "Debug")) return false;
        app.debug = switch (app.debug) {
            .off => .minimal,
            .minimal => .chatty,
            .chatty => .off,
        };
        const notice = std.fmt.bufPrint(&buf, "Netfiles debug {s}\n", .{@tagName(app.debug)}) catch unreachable;
        Io.File.stdout().writeStreamingAll(app.io, notice) catch {};
        return true;
    }

    fn debugTransfer(app: *App, command: Str, target: Target) void {
        app.debug_mutex.lockUncancelable(app.io);
        defer app.debug_mutex.unlock(app.io);
        if (app.debug == .off) return;
        var buf: [4096]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        out.print("9 {s} ", .{command}) catch return;
        const quote = @import("flags.zig").quote;
        quote(&out, target.service) catch return;
        out.writeByte(' ') catch return;
        quote(&out, target.path) catch return;
        out.writeByte('\n') catch return;
        Io.File.stdout().writeStreamingAll(app.io, out.buffered()) catch {};
    }

    fn address(app: *App, a: Alloc, target: Target) !Str {
        return std.fmt.allocPrint(a, "unix!{s}/{s}", .{ app.ns, target.service });
    }
    fn fetch(app: *App, a: Alloc, target: Target) !Buffer {
        var output = Io.Writer.Allocating.init(a);
        const addr = try app.address(a, target);
        const path = addr["unix!".len..];
        const dir = if (try sftp.local(app.io, path))
            try client.fetchBuffer(app.io, a, app.user, addr, target.path, &output.writer)
        else blk: {
            var kind = Io.Writer.Allocating.init(a);
            if (try sftp.run(app.io, a, app.env, .netfilestat, false, target.service, path, target.path, null, &kind.writer) != 0)
                return error.StatFailed;
            if (eq(kind.written(), "nonexistent\n")) return error.MissingLeaf;
            const directory = eq(kind.written(), "directory\n");
            if (!directory and !eq(kind.written(), "file\n")) return error.StatFailed;
            var names = Io.Writer.Allocating.init(a);
            if (try sftp.run(app.io, a, app.env, .netfileget, directory, target.service, path, target.path, null, if (directory) &names.writer else &output.writer) != 0)
                return error.GetFailed;
            if (directory) try @import("columns.zig").arrange(a, names.written(), &output.writer);
            break :blk directory;
        };
        app.debugTransfer(if (dir) "netfileget -d" else "netfileget", target);
        return .{ .name = if (dir) try std.mem.concat(a, u8, &.{ target.name, "/" }) else target.name, .body = output.written() };
    }
    // As in nametowin, the registry identifies our windows, but their
    // names come from Acme's current index. A tag edit can rename a
    // window without sending Get or Put. Caller holds app.mutex.
    fn findWindow(app: *App, a: Alloc, name: Str, except: ?u32) !?u32 {
        if (app.windows.count() == 0) return null;
        var session: client.Session = undefined;
        try session.connect(app.io, app.acme_addr, app.user, "", false);
        defer session.close(app.io);
        const c = &session.client;
        try c.walk("index");
        try c.open(0);
        var index: std.ArrayList(u8) = .empty;
        defer index.deinit(a);
        while (true) {
            const part = try c.read(index.items.len);
            if (part.len == 0) break;
            try index.appendSlice(a, part);
        }
        var lines = std.mem.tokenizeScalar(u8, index.items, '\n');
        while (true) {
            const line = lines.next() orelse return null;
            if (line.len <= 5 * 12) continue;
            const id = std.fmt.parseInt(u32, std.mem.trim(u8, line[0..12], " "), 10) catch continue;
            if (except == id or !app.windows.contains(id)) continue;
            const path = tagPath(line[5 * 12 ..], name) catch continue;
            if (eq(std.mem.trimEnd(u8, path, "/"), name)) return id;
        }
    }

    fn show(app: *App, a: Alloc, target: Target, allow_new: bool) anyerror!void {
        try app.mutex.lock(app.io);
        defer app.mutex.unlock(app.io);
        if (try app.findWindow(a, target.name, null)) |id| {
            var existing: acme.Window = undefined;
            try existing.connect(app.io, app.acme_addr, app.user, id);
            defer existing.close(app.io);
            return select(&existing, target.addr);
        }
        const file = app.fetch(a, target) catch |err| switch (err) {
            error.MissingLeaf => if (allow_new) Buffer{ .name = target.name, .body = "" } else return err,
            else => return err,
        };
        const w = try app.a.create(acme.Window);
        errdefer app.a.destroy(w);
        try w.connect(app.io, app.acme_addr, app.user, null);
        errdefer w.close(app.io);
        errdefer w.ctl("delete\n") catch {};
        try w.ctl(try std.fmt.allocPrint(a, "name {s}\n", .{file.name}));
        // Opening event suppresses Acme's generated file menu. Keep the
        // remote operations available even when this buffer is clean.
        try w.ctl("cleartag\n");
        try w.write("tag", " Get Put Look ");
        if (file.body.len != 0) try w.write("body", file.body);
        try w.ctl("clean\n");
        try select(w, "#0");
        if (target.addr.len != 0) try select(w, target.addr);
        const name = try app.a.dupe(u8, file.name);
        errdefer app.a.free(name);
        try app.windows.put(app.a, w.id, {});
        errdefer _ = app.windows.remove(w.id);
        var events = try acme.Events.open(w);
        errdefer events.close();
        try app.workers.concurrent(app.io, worker, .{ app, w, name, events });
    }
    fn worker(app: *App, w: *acme.Window, initial_name: Str, initial: acme.Events) Io.Cancelable!void {
        var name = initial_name;
        defer {
            app.mutex.lockUncancelable(app.io);
            _ = app.windows.remove(w.id);
            app.mutex.unlock(app.io);
            app.a.free(name);
            w.close(app.io);
            app.a.destroy(w);
        }
        var events = initial;
        defer events.close();
        while (events.next() catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return;
        }) |event| {
            if (app.debugEvent(&event) or event.original.origin != 'M') continue;
            var arena = std.heap.ArenaAllocator.init(app.a);
            defer arena.deinit();
            const handled = app.handle(arena.allocator(), w, &name, event) catch |err| blk: {
                if (err == error.Canceled) return error.Canceled;
                std.debug.print("Netfiles: {s}: {s}\n", .{ name, @errorName(err) });
                break :blk event.original.op != 'L' and event.original.op != 'l';
            };
            if (!handled) {
                events.reply(&event) catch break;
            }
        }
    }
    fn retarget(app: *App, w: *acme.Window, name: *Str, next: Str) !void {
        if (eq(name.*, next)) return;
        try app.mutex.lock(app.io);
        defer app.mutex.unlock(app.io);
        if (try app.findWindow(app.a, std.mem.trimEnd(u8, next, "/"), w.id) != null) return error.AlreadyOpen;
        const replacement = try app.a.dupe(u8, next);
        app.a.free(name.*);
        name.* = replacement;
    }

    fn handle(app: *App, a: Alloc, w: *acme.Window, name: *Str, event: acme.Event) !bool {
        const text = event.target().text.bytes();
        switch (event.original.op) {
            'l', 'L' => {
                const arg = try expandArg(a, w, &event);
                const base = if (std.mem.startsWith(u8, arg, "/")) "" else try currentPath(a, w, name.*);
                try app.show(a, try Target.parse(a, base, arg, null), false);
            },
            'x', 'X' => {
                if (eq(text, "Del")) try w.ctl("del\n") else if (eq(text, "Delete")) try w.ctl("delete\n") else if (eq(text, "Get") or eq(text, "Put")) {
                    const path = try currentPath(a, w, name.*);
                    const target = try Target.parse(a, "", path, null);
                    if (target.addr.len != 0) return error.BadName;
                    const canonical = if (std.mem.endsWith(u8, path, "/")) try std.mem.concat(a, u8, &.{ target.name, "/" }) else target.name;
                    try app.retarget(w, name, canonical);
                    if (eq(text, "Get")) {
                        const file = try app.fetch(a, target);
                        try app.retarget(w, name, file.name);
                        try w.write("addr", ",");
                        try w.write("data", file.body);
                        try select(w, "#0");
                    } else {
                        if (std.mem.endsWith(u8, name.*, "/")) return error.IsDir;
                        var body = Io.Writer.Allocating.init(a);
                        try w.read("body", &body.writer);
                        app.debugTransfer("netfileput", target);
                        const addr = try app.address(a, target);
                        const service_path = addr["unix!".len..];
                        if (try sftp.local(app.io, service_path)) {
                            try client.putBuffer(app.io, app.user, addr, target.path, body.written());
                        } else {
                            var unused = Io.Writer.fixed(&.{});
                            if (try sftp.run(app.io, a, app.env, .netfileput, false, target.service, service_path, target.path, body.written(), &unused) != 0) return error.PutFailed;
                        }
                    }
                    // Like filethread, normalize the tag after a successful
                    // transfer even if the registry key was already canonical.
                    if (!eq(path, name.*)) try w.ctl(try std.fmt.allocPrint(a, "name {s}\n", .{name.*}));
                    try w.ctl("clean\n");
                } else return false;
            },
            else => {},
        }
        return true;
    }
};

fn usage() u8 {
    std.debug.print("usage: Netfiles [-9D]\n", .{});
    return 1;
}

pub fn run(io: Io, gpa: Alloc, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var debug: Debug = .off;
    var trace = false;
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '-') return usage();
        for (arg[1..]) |flag| switch (flag) {
            'D' => debug = .minimal,
            '9' => trace = true,
            else => return usage(),
        };
    }
    if (debug != .off) try Io.File.stdout().writeStreamingAll(io, "netfiles starting\n");
    var setup = std.heap.ArenaAllocator.init(gpa);
    defer setup.deinit();
    const a = setup.allocator();
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    var app = App{ .io = io, .a = gpa, .user = user, .ns = ns, .env = env, .acme_addr = try std.fmt.allocPrint(a, "unix!{s}/acme", .{ns}), .debug = debug };
    defer app.windows.deinit(gpa);
    defer app.workers.cancel(io);
    var session: client.Session = undefined;
    try session.connect(io, try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns}), user, "", trace);
    defer session.close(io);
    const c = &session.client;
    try c.walk("netfileedit");
    try c.open(0);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var off: u64 = 0;
    while (true) {
        const part = try c.read(off);
        if (part.len == 0) return if (pending.items.len == 0) 0 else error.Incomplete;
        off += part.len;
        try pending.appendSlice(gpa, part);
        var data: Str = pending.items;
        while (data.len != 0) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const alloc = arena.allocator();
            const msg = Message.unpack(alloc, &data) catch |err| if (err == error.Incomplete) break else return err;
            const target = Target.parse(alloc, "", msg.data, msg.lookup("addr")) catch continue;
            app.show(alloc, target, true) catch |err| {
                if (err == error.Canceled) return err;
                std.debug.print("Netfiles: {s}: {s}\n", .{ target.name, @errorName(err) });
            };
        }
        if (data.len > 1024 * 1024) return error.MessageTooLong;
        std.mem.copyForwards(u8, pending.items[0..data.len], data);
        pending.shrinkRetainingCapacity(data.len);
    }
}

test "Netfiles resolves directory and file clicks inside the named service" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target = try Target.parse(a, "/n/local/dir/", "../résumé:7", null);
    try std.testing.expectEqualStrings("local", target.service);
    try std.testing.expectEqualStrings("/résumé", target.path);
    try std.testing.expectEqualStrings("7", target.addr);
    try std.testing.expectEqualStrings("/n/local/file", (try Target.parse(a, "/n/local/file", ":#1", null)).name);
    for ([_]Str{ "/n/", "/n/../file", "/n/local/../other", "/tmp/f", "/n/a\\b/hello", "/n/test/\ndelete" }) |bad|
        try std.testing.expectError(error.BadName, Target.parse(a, "", bad, null));
}

test "Netfiles reads a renamed tag without truncating a Del in the path" {
    try std.testing.expectEqualStrings("/n/local/a Del b", try tagPath("/n/local/a Del b Del Put Get Font | Snarf", "/n/local/a"));
    try std.testing.expectEqualStrings("/n/local/a", try tagPath("/n/local/a Del | Look", "old"));
    try std.testing.expectError(error.BadName, tagPath("no commands", "old"));
}
