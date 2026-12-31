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

const Settings = struct {
    path: ?Str = null,
    volume: Str = "main",
    service: ?Str = null,
    host: ?Str = null,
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
    cache: usize = 1000,
    export_path: ?Str = null,
    check: bool = false,

    fn pending(o: *Settings) bool {
        return o.check or o.export_path != null or o.edits.items.len != 0 or o.queries.items.len != 0;
    }
    fn clear(o: *Settings) void {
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
            if (o.terminal) return error.UnsupportedCommand;
            var name = words.next() orelse return error.BadService;
            if (eq(name, "-A")) name = words.next() orelse return error.BadService;
            if (o.service != null or name[0] == '-' or words.next() != null) return error.BadService;
            o.service = name;
            return;
        }
        const cmd = if (eq(first, "fsys")) blk: {
            const volume = words.next() orelse return error.BadConfig;
            if (o.path != null and !eq(o.volume, volume)) return error.MultipleFileSystems;
            if (!eq(o.volume, volume)) o.volume = try o.keep(volume);
            break :blk words.next() orelse return;
        } else first;
        if (eq(cmd, "close") and o.terminal) {
            if (!o.opened or words.next() != null) return error.BadConfig;
            o.opened = false;
            o.readonly = false;
            o.offline = false;
            return;
        }
        if (eq(cmd, "stat") or eq(cmd, "df") or eq(cmd, "epoch") or eq(cmd, "sync")) {
            if (!o.opened or eq(cmd, "stat") != (words.peek() != null)) return error.BadConfig;
            try o.queries.append(o.a, .{ .name = cmd, .args = words.rest() });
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
    const editor: *writes.Editor = @ptrCast(@alignCast(raw));
    editor.qid = qid;
    try editor.flush();
}

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var args = argv;
    var o = Settings{ .a = alloc, .host = env.get("venti"), .zone = env.get("timezone") };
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
    if (o.stdio or o.service != null) return error.Usage;
    if (o.pending()) _ = try execute(io, a, user, env, &o, out);
    o.clear();
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    const tty = try Io.File.stdin().isTty(io);
    while (true) {
        if (tty) try out.print("{s}: ", .{if (o.opened) o.volume else "prompt"});
        try out.flush();
        const raw = try input.interface.takeDelimiter('\n') orelse break;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (eq(line, "exit") or eq(line, "quit")) break;
        if (eq(line, "help")) {
            try out.writeAll("fsys name config path [host]\nopen [-rV] [-c blocks]\nstat df epoch sync check vac create remove wstat snap snapclean close exit\n");
            continue;
        }
        if (line.len == 0 or line[0] == '#') continue;
        defer o.clear();
        const was_open = o.opened;
        const before = o;
        o.command(line, null) catch |err| {
            o = before;
            try out.print("error: {s}\n", .{@errorName(err)});
            continue;
        };
        if (o.pending() or (!was_open and o.opened)) {
            _ = execute(io, a, user, env, &o, out) catch |err| {
                if (!was_open) o.opened = false;
                try out.print("error: {s}\n", .{@errorName(err)});
                continue;
            };
        }
    }
    return 0;
}

const Query = struct {
    name: Str,
    args: Str,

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
    fn runQuery(q: Query, a: Alloc, r: *const fs.Reader, volume: Str, out: *Io.Writer) !void {
        const im = r.image;
        if (eq(q.name, "stat")) {
            var words = std.mem.tokenizeAny(u8, q.args, " \t\r");
            while (words.next()) |path| try stat(a, r, path, out);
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
    const report = o.check or o.export_path != null or o.queries.items.len != 0;
    if (!o.opened or (o.stdio and (report or o.service != null)) or (!o.stdio and !report and o.service == null and !editing and !o.terminal)) return error.Usage;
    const writable = !o.readonly and (o.service != null or o.stdio);
    const d = try @import("ventimove.zig").locked(io, o.path.?, editing or writable);
    defer d.close();
    var im = try fs.Image.open(d);
    if (o.terminal and !o.pending()) return 0;
    var session: vt.Session = undefined;
    const online = !o.offline and o.host != null;
    if (online) try session.connect(io, o.host.?);
    defer if (online) session.close(io);
    if (online) for (o.edits.items) |*action| {
        action.client = &session.client;
    };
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
    var cat = Catalog{ .io = io, .a = a, .arena = alloc, .reader = .{ .image = im, .client = if (online) &session.client else null }, .scratch = try alloc.alloc(u8, h.block_size) };
    for (o.queries.items) |q| try q.runQuery(a, &cat.reader, o.volume, out);
    if (o.check) try @import("fossilcheck.zig").check(a, cat.reader, false, out);
    if (o.export_path) |path| {
        const score = try fs.exportVac(a, &cat.reader, path);
        try out.print("vac:{x}\n", .{&score});
    }
    if (report) {
        try out.flush();
        if (o.service == null) return 0;
    }
    if (writable) {
        const editor = &state.?;
        var backend = ram.Persistence{ .context = editor, .commit = commit, .volume = o.volume, .user = user };
        try backend.serve(io, a, editor.nodes.items, editor.qid, env, o.service, o.debug, out);
        return 0;
    }
    const root = try cat.reader.root(cat.scratch);
    try cat.items.append(alloc, .{ .parent = 0, .offset = 0, .stat = .{ .name = "/", .mode = 0x80000000 | 0o555, .uid = "adm", .gid = "adm", .qid = .{ .path = 1, .kind = 0x80 } } });
    try cat.visit(0, root, 0, 0);
    const image = ram.Image{ .allocator = a, .disk = d, .entries = cat.items.items, .name = "fossil", .debug = o.debug, .enforce_permissions = true, .preserve_qids = true, .volume = o.volume };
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
