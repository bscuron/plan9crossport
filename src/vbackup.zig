// Block-level backups of the filesystems supported by libdiskfs.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const vt = @import("venti.zig");
const disk = @import("diskfs.zig");
const Env = std.process.Environ.Map;

fn allocated(fs: *const disk.FileSystem, i: u64, buf: []u8) !bool {
    fs.readBlock(i, buf) catch |err| switch (err) {
        error.UnallocatedBlock => return false,
        else => return err,
    };
    return true;
}

pub fn cat(io: Io, a: Alloc, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const zero = args.len > 0 and std.mem.eql(u8, args[0], "-z");
    if (zero) args = args[1..];
    if (args.len != 1) return error.Usage;
    const link = try vt.parse(args[0]);
    var session: vt.Session = undefined;
    try session.connect(io, env.get("venti") orelse return error.NoVentiAddress);
    defer session.close(io);
    var source = try disk.VentiDisk.open(a, &session.client, link);
    defer source.close();
    var cache = try disk.Cache.init(a, source.disk(io), source.file.entry.dsize, 16);
    defer cache.deinit();
    var fs = try disk.FileSystem.open(a, cache.disk());
    defer fs.deinit();
    const buf = try a.alloc(u8, fs.blockSize());
    defer a.free(buf);
    const count = fs.blockCount();
    const stdout = Io.File.stdout();
    const sparse = !zero and (try stdout.stat(io)).kind == .file;
    var used: u64 = 0;
    std.debug.print("{d} blocks total\n", .{count});
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        if (try allocated(&fs, i, buf)) {
            used += 1;
        } else if (sparse and i + 1 < count) continue else @memset(buf, 0);
        if (sparse) try stdout.writePositionalAll(io, buf, i * buf.len) else try out.writeAll(buf);
    }
    std.debug.print("{d} blocks in use, {d} file reads\n", .{ used, source.reads });
    return 0;
}

const Options = struct {
    debug: bool = false,
    verbose: bool = false,
    nop: bool = false,
    fast: bool = false,
    workers: u16 = 0,
    mount: ?Str = null,
    place: ?Str = null,
    interval: u32 = 0,
};

fn options(args: *Args) !Options {
    var o = Options{};
    while (args.len > 0 and args.*[0].len > 1 and args.*[0][0] == '-') {
        const arg = args.*[0];
        args.* = args.*[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'V' => o.debug = true,
            'v', 'D' => o.verbose = true,
            'f' => o.fast = true,
            'n' => o.nop = true,
            'i' => {}, // Always look up previous scores on demand.
            'm', 'M', 's', 'w' => {
                const val = try @import("services.zig").value(arg[end..], args);
                switch (flag) {
                    'w' => o.workers = std.fmt.parseInt(u16, val, 10) catch return error.Usage,
                    'm' => o.mount = val,
                    'M' => o.place = std.mem.trimEnd(u8, val, "/"),
                    else => o.interval = std.fmt.parseInt(u32, val, 10) catch return error.Usage,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    return o;
}

fn previous(a: Alloc, c: *vt.Client, fs: *const disk.FileSystem, text: Str, prev: *vt.Score) !vt.File {
    const kind = @tagName(fs.*);
    if (std.mem.cutScalar(u8, text, ':')) |parts| if (!std.mem.eql(u8, parts[0], kind)) return error.WrongFileSystem;
    var link = try vt.parse(text);
    var root_buf: [vt.Root.size]u8 = undefined;
    // Older backups may give the directory score directly.
    if (c.read(link, vt.root_type, &root_buf)) |bytes| {
        const root = try vt.Root.unpack(bytes);
        if (!std.mem.eql(u8, kind, root.kind)) return error.WrongFileSystem;
        prev.* = link;
        link = root.link;
    } else |err| if (err != error.Remote) return err;
    var buf: [vt.Entry.encoded_size]u8 = undefined;
    const raw = try c.read(link, vt.dir_type, &buf);
    vt.extend(vt.dir_type, &buf, raw.len);
    const e = try vt.Entry.unpack(&buf);
    if (e.kind >= vt.dir_type or e.dsize != fs.blockSize() or e.size != fs.blockCount() * fs.blockSize()) return error.WrongFileSystem;
    return vt.File.open(a, c, e, fs.blockSize());
}

fn send(c: *vt.Client, data: Str, score: vt.Score, fast: bool) anyerror!void {
    if (fast) {
        // The upstream server answers zero-length reads of existing
        // nonempty blocks with "read too small".
        if (c.read(score, vt.data_type, &.{})) |_| return else |err| {
            if (err != error.Remote) return err;
            if (std.mem.indexOf(u8, c.reason[0..c.reason_len], "read too small") != null) return;
        }
    }
    _ = try c.write(vt.data_type, data);
}

// Each in-flight block owns its payload and RPC stream. Build pointer
// blocks in scan order on the main session, then drain all pending data
// writes before publishing the new root.
const Worker = struct {
    session: vt.Session = undefined,
    buf: []u8,
    task: ?Io.Future(anyerror!void) = null,

    fn wait(w: *Worker, io: Io) !void {
        if (w.task) |*task| {
            defer w.task = null;
            try task.await(io);
        }
    }

    fn submit(w: *Worker, io: Io, payload: Str, score: vt.Score, fast: bool) !void {
        try w.wait(io);
        const bytes = w.buf[0..payload.len];
        @memcpy(bytes, payload);
        w.task = try io.concurrent(send, .{ &w.session.client, bytes, score, fast });
    }

    fn deinit(w: *Worker, io: Io, a: Alloc) void {
        if (w.task) |*task| task.cancel(io) catch {};
        w.session.close(io);
        a.free(w.buf);
    }
};

pub fn backup(io: Io, a: Alloc, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const o = try options(&args);
    const source = try disk.Disk.open(io, .cwd(), args[0]);
    defer source.close();
    var cache = try disk.Cache.init(a, source, 32768, 16);
    defer cache.deinit();
    var fs = try disk.FileSystem.open(a, cache.disk());
    defer fs.deinit();
    var session: vt.Session = undefined;
    try session.connect(io, env.get("venti") orelse return error.NoVentiAddress);
    defer session.close(io);
    const c = &session.client;
    c.debug = o.debug;
    const bs = fs.blockSize();
    const count = fs.blockCount();
    const kind = @tagName(fs);
    var prev: vt.Score = @splat(0);
    var old: ?vt.File = if (args.len == 2) try previous(a, c, &fs, args[1], &prev) else null;
    defer if (old) |*f| f.close(a);
    var tree = try vt.FileBuilder.init(a, c, vt.data_type, if (old) |f| f.entry.psize else bs - bs % 20, bs);
    defer tree.deinit(a);
    const buf = try a.alloc(u8, bs);
    defer a.free(buf);
    const workers = try a.alloc(Worker, if (o.nop) 0 else @min(o.workers, count));
    defer a.free(workers);
    var active: usize = 0;
    defer for (workers[0..active]) |*w| w.deinit(io, a);
    var cursor: usize = 0;
    var i: u64 = 0;
    var changed: u64 = 0;
    var next = Io.Timestamp.now(io, .real).toSeconds() + o.interval;
    while (i < count) : (i += 1) {
        var link = if (old) |*f| try f.blockScore(i) else vt.empty;
        if (try allocated(&fs, i, buf)) {
            const payload = vt.truncate(vt.data_type, buf);
            const score = vt.score(payload);
            if (!std.mem.eql(u8, &score, &link)) {
                changed += 1;
                if (o.verbose) try out.print("# block {d}: old {x} new {x}\n", .{ i, &link, &score });
                if (!o.nop) {
                    link = score;
                    if (payload.len != 0) {
                        if (workers.len == 0) {
                            try send(c, payload, score, o.fast);
                        } else {
                            const w = &workers[cursor];
                            if (cursor == active) {
                                w.* = .{ .buf = try a.alloc(u8, bs) };
                                errdefer a.free(w.buf);
                                try w.session.connect(io, env.get("venti").?);
                                w.session.client.debug = o.debug;
                                active += 1;
                            }
                            try w.submit(io, payload, score, o.fast);
                            cursor = (cursor + 1) % workers.len;
                        }
                    }
                }
            }
        }
        try tree.append(link, bs);
        if (o.interval != 0 and Io.Timestamp.now(io, .real).toSeconds() >= next) {
            try out.print("# fsscan={d}%\n", .{100 * i / count});
            try out.flush();
            next = Io.Timestamp.now(io, .real).toSeconds() + o.interval;
        }
    }
    if (o.interval != 0) try out.print("# {d} of {d} {d}-byte blocks changed\n", .{ changed, count, bs });
    for (workers[0..active]) |*w| try w.wait(io);
    const entry = try tree.finish();
    const root = vt.Root{ .name = args[0], .kind = kind, .blocksize = bs, .prev = prev, .link = try c.write(vt.dir_type, &try entry.pack()) };
    const result = try c.write(vt.root_type, &try root.pack());
    try c.sync();
    const windows = @import("builtin").os.tag == .windows;
    var hostbuf: [if (windows) 0 else std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname: Str = if (windows) env.get("COMPUTERNAME") orelse "gnot" else std.posix.gethostname(&hostbuf) catch "gnot";
    const host = o.mount orelse env.get("sysname") orelse std.mem.sliceTo(hostname, '.');
    const now = Io.Timestamp.now(io, .real);
    const t = @import("calendar.zig").Civil.localTime(io, env.get("timezone"), now.toSeconds());
    var date_buf: [32]u8 = undefined;
    const date = try std.fmt.bufPrint(&date_buf, "{d}/{d:0>2}{d:0>2}", .{ t.year, t.month, t.day });
    const hour = t.time.getHoursIntoDay();
    const min = t.time.getMinutesIntoHour();
    try out.print("mount /{s}/{s}{s} {s}:{x} {s}/{d:0>2}{d:0>2}\n", .{ host, date, o.place orelse args[0], kind, &result, date, hour, min });
    try out.print("# {s} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} {s} {s}:{x}\n", .{ date, hour, min, t.time.getSecondsIntoMinute(), @as(u16, @intCast(@mod(now.toMilliseconds(), 1000))), args[0], kind, &result });
    return 0;
}
