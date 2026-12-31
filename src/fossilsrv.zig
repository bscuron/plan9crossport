// Fossil image service. Startup commands may come from -c or
// the embedded configuration read by -f. Paths in -f can use * for the image.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const fs = @import("fossil.zig");
const writes = @import("fossilwrite.zig");
const vt = @import("venti.zig");
const disk = @import("diskfs.zig");
const ram = @import("ramfs.zig");
const Args = []const [:0]const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Schedule = struct {
    archive: ?u32 = null,
    interval: ?u32 = null,
    lifetime: ?u32 = null,
    last: u32 = 0,
    cleaned: u32 = 0,

    fn enabled(s: Schedule) bool {
        return s.archive != null or (s.interval orelse 0) != 0 or s.lifetime != null;
    }
    fn parse(s: *Schedule, args: Str) !void {
        var words = std.mem.tokenizeAny(u8, args, " \t\r");
        while (words.next()) |flag| {
            const arg = words.next() orelse return error.MissingValue;
            const value = if (eq(arg, "none")) null else try std.fmt.parseInt(u32, arg, 10);
            if (eq(flag, "-a")) {
                if (value) |v| {
                    if (arg.len != 4 or v / 100 >= 24 or v % 100 >= 60) return error.InvalidTime;
                    s.archive = (v / 100) * 60 + v % 100;
                } else s.archive = null;
            } else if (eq(flag, "-s")) s.interval = value else if (eq(flag, "-t")) s.lifetime = value else return error.BadConfig;
        }
    }
    fn show(s: Schedule, out: *Io.Writer) !void {
        try out.writeAll("\tsnaptime -a ");
        if (s.archive) |v| try out.print("{d:0>2}{d:0>2}", .{ v / 60, v % 60 }) else try out.writeAll("none");
        try out.writeAll(" -s ");
        if (s.interval) |v| try out.print("{d}", .{v}) else try out.writeAll("none");
        try out.writeAll(" -t ");
        if (s.lifetime) |v| try out.print("{d}", .{v}) else try out.writeAll("none");
        try out.writeByte('\n');
    }
};

const Live = struct {
    editor: *writes.Editor,
    client: ?*vt.Client,
    zone: ?Str,
    schedule: Schedule,
    fn edit(live: *Live, actions: []writes.Action, state: ram.Control.State) !void {
        const e = live.editor;
        for (actions) |*action| action.client = live.client;
        // Stage each command privately so a failed multi-path remove
        // cannot leave partial edits in a connected client's view.
        var staged = try writes.Editor.open(e.a, e.im);
        defer staged.deinit();
        var failure: ?anyerror = null;
        staged.apply(actions) catch |err| {
            failure = err;
        };
        {
            // A failed archive upload may have committed a local snapshot.
            // Reload the published root or stop accepting further writes.
            errdefer state.failed.* = true;
            if (failure != null) {
                var current = try writes.Editor.open(e.a, try fs.Image.open(e.im.disk));
                defer current.deinit();
                try e.adopt(&current);
            } else try e.adopt(&staged);
            state.next_path.* = e.qid;
        }
        if (failure) |err| return err;
    }

    fn tick(raw: *anyopaque, now: u32) !u64 {
        const live: *Live = @ptrCast(@alignCast(raw));
        const e = live.editor;
        const s = &live.schedule;
        if (!s.enabled()) return e.qid;
        const minute = now / 60;
        if (s.last == minute) return e.qid;
        const first = s.last == 0;
        s.last = minute;
        var actions: [3]writes.Action = undefined;
        var n: usize = 0;
        if (s.interval) |step| if (step != 0 and minute % step == 0) {
            actions[n] = .{ .op = "snap", .args = "", .zone = live.zone };
            n += 1;
        };
        if (s.archive) |arch| {
            const tm = @import("calendar.zig").Civil.localTime(e.im.disk.io, live.zone, now);
            const local = @as(u32, tm.time.getHoursIntoDay()) * 60 + tm.time.getMinutesIntoHour();
            if (local == arch or (first and !try e.hasArchive(live.zone, if (local < arch) now -| 86400 else now))) {
                actions[n] = .{ .op = "snap", .args = "-a", .zone = live.zone, .client = live.client };
                n += 1;
            }
        }
        var age: [16]u8 = undefined;
        if (s.lifetime) |life| if (s.cleaned == 0 or minute -| s.cleaned > life) {
            s.cleaned = minute;
            actions[n] = .{ .op = "snapclean", .args = try std.fmt.bufPrint(&age, "{d}", .{life}) };
            n += 1;
        };
        if (n == 0) return e.qid;
        var fresh = try writes.Editor.open(e.a, e.im);
        defer fresh.deinit();
        try fresh.apply(actions[0..n]);
        try e.adopt(&fresh);
        return e.qid;
    }
};

const Settings = struct {
    schedule: Schedule = .{},
    show_times: bool = false,
    path: ?Str = null,
    volume: Str = "main",
    service: ?Str = null,
    host: ?Str = null,
    redial: bool = false,
    debug: bool = false,
    stdio: bool = false,
    offline: bool = false,
    opened: bool = false,
    readonly: bool = false,
    a: Alloc = undefined,
    zone: ?Str = null,
    edits: std.ArrayList(writes.Action) = .empty,
    queries: std.ArrayList(Query) = .empty,
    terminal: bool = false,
    can_halt: bool = false,
    halted: bool = false,
    input: ?*Io.Reader = null,
    tty: bool = false,
    cache: usize = 1000,
    export_path: ?Str = null,
    check: bool = false,

    fn pending(o: *Settings) bool {
        return (o.redial and o.opened) or o.show_times or o.check or o.export_path != null or o.edits.items.len != 0 or o.queries.items.len != 0;
    }
    fn clear(o: *Settings) void {
        o.redial = false;
        o.show_times = false;
        o.check = false;
        o.export_path = null;
        o.edits.clearRetainingCapacity();
        o.queries.clearRetainingCapacity();
    }
    fn keep(o: *Settings, value: Str) !Str {
        return if (o.terminal) try o.a.dupe(u8, value) else value;
    }
    fn command(o: *Settings, line: Str, current: ?Str) !void {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = words.next() orelse return;
        if (first[0] == '#') return;
        if (eq(first, "srv")) {
            var name = words.next() orelse return error.BadService;
            if (eq(name, "-A")) name = words.next() orelse return error.BadService;
            if (o.service != null or name[0] == '-' or words.next() != null) return error.BadService;
            o.service = try o.keep(name);
            return;
        }
        const cmd = if (eq(first, "fsys")) blk: {
            const volume = words.next() orelse return error.BadConfig;
            if (o.path != null and !eq(o.volume, volume)) return error.MultipleFileSystems;
            if (!eq(o.volume, volume)) o.volume = try o.keep(volume);
            break :blk words.next() orelse return;
        } else first;
        if (eq(cmd, "halt") or eq(cmd, "unhalt")) {
            if (words.next() != null) return error.BadConfig;
            if (!o.can_halt) return error.WritableServiceRequired;
            const halt = eq(cmd, "halt");
            if (halt == o.halted) return if (halt) error.Halted else error.NotHalted;
            o.halted = halt;
            return;
        }
        if (o.halted and !eq(cmd, "check")) return error.Halted;
        if (eq(cmd, "venti")) {
            if (o.path == null) return error.MissingPath;
            if (o.offline) return error.Offline;
            if (words.next()) |host| o.host = try o.keep(host);
            if (words.next() != null) return error.BadConfig;
            o.redial = o.opened;
            return;
        }
        if (eq(cmd, "unconfig")) {
            if (o.opened or o.service != null) return error.AlreadyOpen;
            if (o.path == null or words.next() != null) return error.BadConfig;
            o.path = null;
            o.host = null;
            o.schedule = .{};
            o.cache = 1000;
            return;
        }
        if (eq(cmd, "close") and o.terminal) {
            if (!o.opened or words.next() != null) return error.BadConfig;
            o.opened = false;
            o.readonly = false;
            o.offline = false;
            return;
        }
        if (eq(cmd, "snaptime")) {
            if (!o.opened) return error.MissingPath;
            if (words.peek() == null) o.show_times = true else {
                if (o.readonly) return error.ReadOnly;
                try o.schedule.parse(words.rest());
            }
            return;
        }
        const has_args = eq(cmd, "stat") or eq(cmd, "block") or eq(cmd, "label");
        if (has_args or eq(cmd, "df") or eq(cmd, "epoch") or eq(cmd, "sync")) {
            if (!o.opened or has_args != (words.peek() != null)) return error.BadConfig;
            // Parse the entire query before committing any staged edits.
            const request = if (eq(cmd, "block") or eq(cmd, "label")) try Query.inspect(cmd, words.rest()) else null;
            try o.queries.append(o.a, .{ .name = cmd, .args = words.rest(), .request = request });
            return;
        }
        if (eq(cmd, "snapclean") or eq(cmd, "snap") or eq(cmd, "create") or eq(cmd, "remove") or eq(cmd, "wstat")) {
            if (!o.opened or o.readonly) return error.ReadOnly;
            try o.edits.append(o.a, .{ .op = cmd, .args = words.rest(), .zone = o.zone });
            return;
        }
        if (eq(cmd, "vac") or eq(cmd, "check")) {
            if (!o.opened) return error.MissingPath;
            if (eq(cmd, "vac")) o.export_path = words.next() orelse return error.MissingPath else o.check = true;
            if (words.next() != null) return error.BadConfig;
            return;
        }
        if (eq(cmd, "config")) {
            if (o.opened) return error.AlreadyOpen;
            const path = words.next() orelse return error.MissingPath;
            o.path = if (eq(path, "*")) current orelse return error.MissingPath else try o.keep(path);
            if (words.next()) |host| o.host = try o.keep(host);
            if (words.next() != null) return error.BadConfig;
        } else if (eq(cmd, "open")) {
            if (o.opened) return error.AlreadyOpen;
            if (o.path == null) return error.MissingPath;
            while (words.next()) |flag| {
                if (eq(flag, "-c")) {
                    o.cache = try std.fmt.parseInt(usize, words.next() orelse return error.MissingSize, 10);
                    if (o.cache == 0) return error.InvalidSize;
                    continue;
                }
                if (flag[0] != '-') return error.BadConfig;
                for (flag[1..]) |f| switch (f) {
                    'V' => o.offline = true,
                    'r' => o.readonly = true,
                    'a', 'A' => {},
                    else => return error.UnsupportedOption,
                };
            }
            o.opened = true;
        } else return error.UnsupportedCommand;
    }
    fn configure(o: *Settings, io: Io, a: Alloc, path: Str) !void {
        const d = try disk.Disk.open(io, .cwd(), path);
        defer d.close();
        const b = try a.alloc(u8, 1024);
        try d.read(fs.config_offset, b);
        if (!std.mem.startsWith(u8, b, fs.config_magic)) return error.BadConfigHeader;
        var lines = std.mem.tokenizeScalar(u8, std.mem.sliceTo(b[fs.config_magic.len..], 0), '\n');
        while (lines.next()) |line| try o.command(line, path);
    }
};

const Source = struct {
    catalog: *Catalog,
    file: fs.Entry,
    fn read(raw: *anyopaque, pos: u64, out: []u8) !void {
        const s: *Source = @ptrCast(@alignCast(raw));
        const c = s.catalog;
        try c.lock.lock(c.io);
        defer c.lock.unlock(c.io);
        if (try c.reader.readAt(s.file, pos, out, c.scratch) != out.len) return error.ShortRead;
    }
};

const Catalog = struct {
    a: Alloc,
    io: Io,
    arena: Alloc,
    reader: fs.Reader,
    items: std.ArrayList(ram.ImageEntry) = .empty,
    scratch: []u8,
    lock: Io.Mutex = .init,

    fn visit(c: *Catalog, parent: usize, pair: fs.Pair, base: u64, depth: u16) anyerror!void {
        if (depth > 256) return error.TooDeep;
        var it = try fs.Iterator.init(c.a, &c.reader, pair);
        defer it.deinit();
        while (try it.next()) |item| {
            const offset = try std.math.add(u64, base, item.dir.qidoffset);
            var entry = try @import("vacfs.zig").imageEntry(c.arena, parent, item.dir, offset, item.data.file.size);
            if (item.children == null) {
                const source = try c.arena.create(Source);
                source.* = .{ .catalog = c, .file = item.data };
                entry.reader = .{ .context = source, .read = Source.read };
            }
            const index = c.items.items.len;
            try c.items.append(c.arena, entry);
            if (item.children) |children| try c.visit(index, children, offset, depth + 1);
        }
    }
};

fn commit(raw: *anyopaque, qid: u64) !void {
    const live: *Live = @ptrCast(@alignCast(raw));
    const editor = live.editor;
    editor.qid = qid;
    try editor.flush();
}

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var args = argv;
    var o = Settings{ .a = alloc, .zone = env.get("timezone") };
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |f, end| switch (f) {
            'D' => o.debug = true,
            't' => o.terminal = true,
            'i' => o.stdio = true,
            'c', 'f' => {
                const val = try @import("services.zig").value(arg[end..], &args);
                if (f == 'c') try o.command(val, null) else try o.configure(io, alloc, val);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 0) return error.Usage;
    if (!o.terminal) return execute(io, a, user, env, &o, out);
    if (o.stdio) return error.Usage;
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    o.input = &input.interface;
    o.tty = try Io.File.stdin().isTty(io);
    if (o.service == null and o.pending()) _ = try execute(io, a, user, env, &o, out);
    while (true) {
        if (o.service == null) {
            o.clear();
            var console = Console{ .io = io, .a = a, .o = &o, .out = out, .user = user, .env = env };
            try console.loop(null);
            if (o.service == null) return 0;
        }
        _ = try execute(io, a, user, env, &o, out);
        if (o.opened) return 0;
        o.service = null;
    }
}

// Session contains pointers into its own read/write buffers. Keep each
// connection at a stable address while negotiating a possible replacement.
const Remote = struct {
    session: ?*vt.Session = null,

    fn dial(remote: *Remote, io: Io, a: Alloc, host: Str) !*vt.Client {
        const session = try a.create(vt.Session);
        errdefer a.destroy(session);
        try session.connect(io, host);
        remote.session = session;
        return &session.client;
    }
    fn close(remote: *Remote, io: Io, a: Alloc) void {
        const session = remote.session orelse return;
        session.close(io);
        a.destroy(session);
        remote.session = null;
    }
};

const Console = struct {
    io: Io,
    a: Alloc,
    o: *Settings,
    out: *Io.Writer,
    user: Str,
    env: *const std.process.Environ.Map,
    catalog: ?*Catalog = null,
    live: ?*Live = null,
    remote: ?*Remote = null,

    fn posted(raw: *anyopaque, state: ?ram.Control.State) anyerror!void {
        const c: *Console = @ptrCast(@alignCast(raw));
        c.o.clear();
        c.o.can_halt = state != null;
        defer c.o.can_halt = false;
        try c.loop(state);
    }

    fn loop(c: *Console, state: ?ram.Control.State) anyerror!void {
        const o = c.o;
        const out = c.out;
        // Release the service before the listener cancels client sessions.
        defer if (o.halted) {
            state.?.mutex.unlock(c.io);
            o.halted = false;
        };
        while (true) {
            if (o.tty) try out.print("{s}: ", .{if (o.opened) o.volume else "prompt"});
            try out.flush();
            const raw = try o.input.?.takeDelimiter('\n') orelse break;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (eq(line, "exit") or eq(line, "quit")) break;
            if (eq(line, "help")) {
                try out.writeAll("fsys name config path [host]\nopen [-rV] [-c blocks]\nsrv name venti [address] stat label block df epoch sync check halt unhalt vac create remove wstat snap snapclean snaptime close unconfig exit\n");
                continue;
            }
            if (line.len == 0 or line[0] == '#') continue;
            defer o.clear();
            const before = o.*;
            o.command(line, null) catch |err| {
                o.* = before;
                try out.print("error: {s}\n", .{@errorName(err)});
                continue;
            };
            if (o.halted != before.halted) {
                // The service commits synchronously under the same lock.
                // Holding it across prompts also pauses scheduled snapshots.
                const mutex = state.?.mutex;
                if (o.halted) {
                    mutex.lock(c.io) catch |err| {
                        o.halted = false;
                        return err;
                    };
                } else mutex.unlock(c.io);
                continue;
            }
            if (c.catalog != null) {
                if (!o.opened) return;
                c.active(state) catch |err| {
                    o.schedule = before.schedule;
                    o.host = before.host;
                    try out.print("error: {s}\n", .{@errorName(err)});
                };
            } else if (o.service != null) {
                if (o.opened) return;
                o.service = null;
                try out.writeAll("error: MissingPath\n");
            } else if (o.pending() or (!before.opened and o.opened)) {
                _ = execute(c.io, c.a, c.user, c.env, o, out) catch |err| {
                    o.host = before.host;
                    if (!before.opened) o.opened = false;
                    try out.print("error: {s}\n", .{@errorName(err)});
                    continue;
                };
            }
        }
    }

    fn active(c: *Console, state: ?ram.Control.State) !void {
        const o = c.o;
        const cat = c.catalog.?;
        // Connect before locking. Existing clients continue to use the
        // previous session until the new handshake has succeeded.
        var replacement = Remote{};
        defer replacement.close(c.io, c.a);
        const client = if (o.redial) try replacement.dial(c.io, c.a, o.host orelse c.env.get("venti") orelse return error.NoVentiAddress) else null;
        const mutex = if (state) |s| s.mutex else &cat.lock;
        if (!o.halted) try mutex.lock(c.io);
        defer if (!o.halted) mutex.unlock(c.io);
        if (state) |s| if (s.failed.*) return error.StorageUnavailable;
        if (client) |new_client| {
            std.mem.swap(Remote, &replacement, c.remote.?);
            cat.reader.client = new_client;
            if (c.live) |live| live.client = new_client;
            return;
        }
        if (state) |s| {
            const live = c.live.?;
            if (o.schedule.archive != null and live.client == null) return error.NoVentiAddress;
            if (o.edits.items.len != 0) try live.edit(o.edits.items, s);
            // Retain scheduler bookkeeping when updating the policy.
            o.schedule.last = live.schedule.last;
            o.schedule.cleaned = live.schedule.cleaned;
            live.schedule = o.schedule;
            cat.reader.image = live.editor.im;
        }
        try reports(c.a, o, &cat.reader, c.out);
    }
};

fn reports(a: Alloc, o: *Settings, reader: *fs.Reader, out: *Io.Writer) !void {
    if (o.show_times) try o.schedule.show(out);
    for (o.queries.items) |q| try q.runQuery(a, reader, o.volume, out);
    if (o.check) try @import("fossilcheck.zig").check(a, reader.*, false, out);
    if (o.export_path) |path| {
        const score = try fs.exportVac(a, reader, path);
        try out.print("vac:{x}\n", .{&score});
    }
}

const Query = struct {
    name: Str,
    args: Str,
    request: ?Inspect,

    fn stat(a: Alloc, r: *const fs.Reader, path: Str, out: *Io.Writer) !void {
        const buf = try a.alloc(u8, r.image.header.block_size);
        defer a.free(buf);
        var pair = try r.root(buf);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |name| {
            var it = try fs.Iterator.init(a, r, pair);
            defer it.deinit();
            while (try it.next()) |item| {
                if (!eq(item.dir.name, name)) continue;
                if (parts.peek() == null) return show(out, path, item.dir, item.data.file.size);
                pair = item.children orelse return error.NotDir;
                break;
            } else return error.FileNotFound;
        }
        try r.block(fs.reference(r.image.super.active), vt.dir_type, 1, buf);
        const root = try fs.Entry.unpack(buf[0..40]);
        const raw = try r.leaf(root, 0, buf);
        const meta = try fs.Entry.unpack(raw[80..120]);
        const d = try @import("vac.zig").Meta.init(try r.leaf(meta, 0, buf));
        try show(out, path, try d.get(0), pair.data.file.size);
    }

    fn show(out: *Io.Writer, path: Str, d: @import("vac.zig").Dir, length: u64) !void {
        try out.writeAll("\tstat");
        for ([_]Str{ path, d.name, d.uid, d.gid }) |s| {
            try out.writeByte(' ');
            try @import("flags.zig").quote(out, s);
        }
        try out.writeByte(' ');
        for ("YUGalLdHSATs", 9..) |flag, i| if (d.mode & (@as(u32, 1) << @intCast(i)) != 0) try out.writeByte(flag);
        try out.print("{o} {d}\n", .{ d.mode & 0o777, if (d.isDir()) 0 else length });
    }
    fn number(out: *Io.Writer, n: u64) !void {
        var buf: [24]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "{d}", .{n});
        for (s, 0..) |byte, i| {
            if (i != 0 and (s.len - i) % 3 == 0) try out.writeByte(',');
            try out.writeByte(byte);
        }
    }
    const Inspect = struct { addr: u32, offset: u32 = 0, count: u32 = std.math.maxInt(u32) };

    fn inspect(name: Str, args: Str) !Inspect {
        var words = std.mem.tokenizeAny(u8, args, " \t\r");
        var request = Inspect{ .addr = try std.fmt.parseInt(u32, words.next() orelse return error.BadConfig, 0) };
        if (eq(name, "block")) {
            request.offset = try std.fmt.parseInt(u32, words.next() orelse return error.BadConfig, 0);
            if (words.next()) |count| request.count = try std.fmt.parseInt(u32, count, 0);
        }
        if (words.next() != null) return error.BadConfig;
        return request;
    }

    fn runQuery(q: Query, a: Alloc, r: *const fs.Reader, volume: Str, out: *Io.Writer) !void {
        const im = r.image;
        if (eq(q.name, "stat")) {
            var words = std.mem.tokenizeAny(u8, q.args, " \t\r");
            while (words.next()) |path| try stat(a, r, path, out);
        } else if (eq(q.name, "label")) {
            const req = q.request.?;
            const l = try im.label(req.addr);
            try out.print("label 0x{x} {d} {d} {d} {d} 0x{x}\n", .{ req.addr, l.kind, l.state, l.epoch, l.close, l.tag });
        } else if (eq(q.name, "block")) {
            const req = q.request.?;
            const size = im.header.block_size;
            if (req.offset >= size) return error.BadOffset;
            const n = @min(req.count, size - req.offset);
            const buf = try a.alloc(u8, req.offset + n);
            defer a.free(buf);
            try im.read(req.addr, buf);
            try out.print("\tblock 0x{x} {d} {d} {X}\n", .{ req.addr, req.offset, n, buf[req.offset..] });
        } else if (eq(q.name, "epoch")) {
            try out.print("\tlow {d} hi {d}\n", .{ im.super.low, im.super.high });
        } else if (eq(q.name, "df")) {
            const h = im.header;
            const count = h.count();
            var used: u64 = 0;
            for (0..count) |index| {
                const label = try im.label(@intCast(index));
                if (label.state != 0 and label.close > im.super.low and label.close != label.epoch) used += 1;
            }
            try out.print("\t{s}: ", .{volume});
            try number(out, used * h.block_size);
            try out.writeAll(" used + ");
            try number(out, (count - used) * h.block_size);
            try out.writeAll(" free = ");
            try number(out, @as(u64, count) * h.block_size);
            try out.print(" ({d:.1}% used)\n", .{@as(f64, @floatFromInt(used)) * 100 / @as(f64, @floatFromInt(count))});
        } else if (eq(q.name, "sync")) {
            // The image writer already synchronizes each transaction.
            try out.print("\t{s} sync: wrote 0 blocks\n", .{volume});
        }
    }
};

fn execute(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, o: *Settings, out: *Io.Writer) !u8 {
    var temporary = std.heap.ArenaAllocator.init(a);
    defer temporary.deinit();
    const alloc = temporary.allocator();
    const editing = o.edits.items.len != 0;
    const report = o.show_times or o.check or o.export_path != null or o.queries.items.len != 0;
    if (!o.opened or (o.stdio and (report or o.service != null)) or (!o.stdio and !report and o.service == null and !editing and !o.terminal)) return error.Usage;
    const writable = !o.readonly and (o.service != null or o.stdio);
    const d = try @import("ventimove.zig").locked(io, o.path.?, editing or writable);
    defer d.close();
    var im = try fs.Image.open(d);
    if (o.terminal and o.service == null and !o.pending()) return 0;
    var remote = Remote{};
    defer remote.close(io, a);
    const host = o.host orelse env.get("venti");
    if (o.redial and host == null) return error.NoVentiAddress;
    const client = if (!o.offline and host != null) try remote.dial(io, a, host.?) else null;
    for (o.edits.items) |*action| action.client = client;
    var state = if (editing or writable) try writes.Editor.open(a, im) else null;
    defer if (state) |*editor| editor.deinit();
    if (state) |*editor| {
        try editor.apply(o.edits.items);
        if (!report and o.service == null and !o.stdio) return 0;
        im = editor.im;
    }
    const h = im.header;
    var cache = try disk.Cache.init(a, d, h.block_size, @min(o.cache, h.end));
    defer cache.deinit();
    im.disk = cache.disk();
    var cat = Catalog{ .io = io, .a = a, .arena = alloc, .reader = .{ .image = im, .client = client }, .scratch = try alloc.alloc(u8, h.block_size) };
    try reports(a, o, &cat.reader, out);
    var console = Console{ .io = io, .a = a, .o = o, .out = out, .user = user, .env = env, .catalog = &cat, .remote = &remote };
    const control: ?ram.Control = if (o.terminal) .{ .context = &console, .run = Console.posted } else null;
    if (report) {
        try out.flush();
        if (o.service == null) return 0;
    }
    if (writable) {
        const editor = &state.?;
        if (o.schedule.archive != null and client == null) return error.NoVentiAddress;
        var live = Live{ .editor = editor, .client = client, .zone = o.zone, .schedule = o.schedule };
        console.live = &live;
        var backend = ram.Persistence{ .control = control, .context = &live, .tick = if (o.terminal or o.schedule.enabled()) Live.tick else null, .commit = commit, .volume = o.volume, .user = user };
        try backend.serve(io, a, editor.nodes.items, editor.qid, env, o.service, o.debug, out);
        return 0;
    }
    const root = try cat.reader.root(cat.scratch);
    try cat.items.append(alloc, .{ .parent = 0, .offset = 0, .stat = .{ .name = "/", .mode = 0x80000000 | 0o555, .uid = "adm", .gid = "adm", .qid = .{ .path = 1, .kind = 0x80 } } });
    try cat.visit(0, root, 0, 0);
    const image = ram.Image{ .control = control, .allocator = a, .disk = d, .entries = cat.items.items, .name = "fossil", .debug = o.debug, .enforce_permissions = true, .preserve_qids = true, .volume = o.volume };
    try image.serve(user, env, o.service, out);
    return 0;
}

test "Fossil startup sequence resolves the embedded configuration path" {
    const t = std.testing;
    var o = Settings{};
    try o.command("srv -A fossil", null);
    try o.command("fsys main config *", "/tmp/test image");
    try o.command("fsys main open -rV -c 64", null);
    try t.expectEqualStrings("/tmp/test image", o.path.?);
    try t.expectEqualStrings("fossil", o.service.?);
    try t.expect(o.opened and o.offline);
    try t.expectEqual(64, o.cache);
    try t.expectError(error.MultipleFileSystems, o.command("fsys other open", null));
}

test "scheduled Fossil snapshots preserve open file slots and fire once per minute" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const a = t.allocator;
    const file = try tmp.dir.createFile(io, "fs", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 2 * 1024 * 1024);
    try fs.format(io, a, file, 4096, "test", false);
    const d = disk.Disk{ .io = io, .source = .{ .file = file }, .size = 2 * 1024 * 1024 };
    var editor = try writes.Editor.open(a, try fs.Image.open(d));
    defer editor.deinit();
    try editor.apply(&.{.{ .op = "create", .args = "/active/test adm adm 644" }});
    const index = for (editor.nodes.items, 0..) |slot, i| {
        if (slot != null and eq(slot.?.stat.name, "test")) break i;
    } else return error.MissingFile;
    const node = &editor.nodes.items[index].?;
    const qid = node.stat.qid.path;
    node.opens = 2;
    var live = Live{ .editor = &editor, .client = null, .zone = null, .schedule = .{} };
    try t.expectError(error.InvalidTime, live.schedule.parse("-a 2440"));
    try live.schedule.parse("-a none -s 5 -t 60");
    _ = try Live.tick(&live, 60 * 9);
    try t.expectEqual(1, editor.im.super.high);
    _ = try Live.tick(&live, 60 * 10);
    _ = try Live.tick(&live, 60 * 10 + 45);
    try t.expectEqual(2, editor.im.super.high);
    try t.expectEqual(2, node.opens);
    try t.expectEqual(qid, node.stat.qid.path);
    try t.expectEqualStrings("test", node.stat.name);
    var failed = false;
    var next = editor.qid;
    var mutex: Io.Mutex = .init;
    const state = ram.Control.State{ .mutex = &mutex, .next_path = &next, .failed = &failed };
    var rename = [_]writes.Action{.{ .op = "wstat", .args = "/active/test renamed - - - -" }};
    try live.edit(&rename, state);
    var invalid = [_]writes.Action{.{ .op = "remove", .args = "/active/renamed /missing" }};
    try t.expectError(error.FileNotFound, live.edit(&invalid, state));
    try t.expect(!failed);
    try t.expectEqual(editor.qid, next);
    try t.expectEqual(2, node.opens);
    try t.expectEqual(qid, node.stat.qid.path);
    try t.expectEqualStrings("renamed", node.stat.name);
}
