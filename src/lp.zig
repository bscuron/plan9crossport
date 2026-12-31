// The local lp spooler. Job files use the scheduler's numeric name and a
// separate id record containing the origin, user, job name and retry count.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Request = @import("lpwire.zig").Request;
const tr2post = @import("tr2post.zig");

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn has(s: Str, sub: Str) bool {
    return std.mem.find(u8, s, sub) != null;
}
fn component(s: Str) bool {
    return s.len != 0 and !eq(s, ".") and !eq(s, "..") and std.mem.findAny(u8, s, "/\\:\t\r\n ") == null;
}
const Device = struct {
    name: Str,
    location: Str,
    host: Str,
    output: Str,
    class: Str,
    process: Str,
    spooler: Str,
    status: Str,
    kill: Str,
    daemon: Str,
    sched: Str,
    fn parse(line: Str) ?Device {
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        var fields: [12]Str = undefined;
        for (&fields) |*p| p.* = tokens.next() orelse return null;
        if (fields[0][0] == '#' or !component(fields[0])) return null;
        return .{ .name = fields[0], .location = fields[1], .host = fields[2], .output = fields[3], .class = fields[5], .process = fields[6], .spooler = fields[7], .status = fields[8], .kill = fields[9], .daemon = fields[10], .sched = fields[11] };
    }
};
const Options = struct {
    dest: Str = "",
    process: ?Str = null,
    user: Str,
    origin: Str,
    query: bool = false,
    kill: bool = false,
    queue_only: bool = false,
    reset: bool = false,
    reverse: bool = false,
    pages: Str = "",
    font: Str = "",
    lines: Str = "",
    post: std.ArrayList([:0]const u8) = .empty,
    fn parse(opt: *Options, a: Alloc, args: Args) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const flags = args[i][1..];
            i += 1;
            if (eq(flags, "-")) break;
            for (flags, 0..) |c, j| switch (c) {
                'q' => opt.query = true,
                'k' => opt.kill = true,
                'Q' => opt.queue_only = true,
                'R' => opt.reset = true,
                'D', 'H' => {},
                'r' => opt.reverse = true,
                'L' => try opt.post.append(a, "-pl"),
                'M', 'c', 'd', 'f', 'i', 'l', 'm', 'n', 'o', 'p', 't', 'u', 'x', 'y' => {
                    const val: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                        if (i == args.len) return error.Usage;
                        i += 1;
                        break :blk args[i - 1];
                    };
                    if (c == 'o') opt.pages = val;
                    switch (c) {
                        'f' => opt.font = val,
                        'l' => opt.lines = val,
                        'd' => opt.dest = val,
                        'p' => opt.process = val,
                        'M' => if (eq(opt.user, "daemon")) {
                            opt.origin = val;
                        },
                        'u' => opt.user = val,
                        'c', 'm', 'n', 'o', 'x', 'y' => try opt.post.append(a, try std.fmt.allocPrintSentinel(a, "-{c}{s}", .{ c, val }, 0)),
                        else => {},
                    }
                    break;
                },
                else => return error.Usage,
            };
        }
        return i;
    }
};
const Job = struct {
    name: Str,
    id: Str,
    user: Str,
    attempt: Str,
    size: u64,
    mtime: i128,
    fn before(_: void, a: Job, b: Job) bool {
        return if (a.mtime == b.mtime) std.mem.lessThan(u8, a.name, b.name) else a.mtime < b.mtime;
    }
};
fn validJob(name: Str) bool {
    const dot = std.mem.findScalar(u8, name, '.') orelse return false;
    if (dot == 0 or dot + 1 == name.len or name[dot + 1] == '0') return false;
    for (name, 0..) |c, i| if (i != dot and !std.ascii.isDigit(c)) return false;
    return true;
}
const Queue = struct {
    io: Io,
    a: Alloc,
    dir: Io.Dir,
    fn enqueue(q: Queue, opt: Options, serial: u32, index: usize, data: Str) !void {
        if (!component(opt.user) or !component(opt.origin)) return error.InvalidOwner;
        const name = try std.fmt.allocPrint(q.a, "{d}.{d}", .{ serial, index });
        const id = try std.mem.concat(q.a, u8, &.{ name, "id" });
        const temp = try std.mem.concat(q.a, u8, &.{ ".", id });
        const record = try std.fmt.allocPrint(q.a, "{s} {s} {s} 0\n", .{ opt.origin, opt.user, name });
        const file = try q.dir.createFile(q.io, name, .{ .exclusive = true });
        errdefer q.dir.deleteFile(q.io, name) catch {};
        {
            defer file.close(q.io);
            try file.writeStreamingAll(q.io, data);
        }
        const meta = try q.dir.createFile(q.io, temp, .{ .exclusive = true });
        errdefer q.dir.deleteFile(q.io, temp) catch {};
        {
            defer meta.close(q.io);
            try meta.writeStreamingAll(q.io, record);
        }
        // A job becomes visible to the scheduler only after its id is published.
        try q.dir.renamePreserve(temp, q.dir, id, q.io);
    }
    fn jobs(q: Queue) ![]const Job {
        var list: std.ArrayList(Job) = .empty;
        var it = q.dir.iterate();
        while (try it.next(q.io)) |entry| {
            if (!validJob(entry.name)) continue;
            const name = try q.a.dupe(u8, entry.name);
            const stat = q.dir.statFile(q.io, name, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .file) continue;
            const meta = try std.mem.concat(q.a, u8, &.{ name, "id" });
            const record = q.dir.readFileAlloc(q.io, meta, q.a, .limited(4096)) catch continue;
            var fields = std.mem.tokenizeAny(u8, record, " \t\r\n");
            const origin = fields.next() orelse continue;
            const user = fields.next() orelse continue;
            if (!eq(fields.next() orelse continue, name)) continue;
            try list.append(q.a, .{ .name = name, .id = try std.mem.concat(q.a, u8, &.{ origin, name }), .user = user, .attempt = fields.next() orelse continue, .size = stat.size, .mtime = stat.mtime.nanoseconds });
        }
        std.mem.sort(Job, list.items, {}, Job.before);
        return list.items;
    }
    fn remove(q: Queue, job: Job) !void {
        try q.dir.deleteFile(q.io, try std.mem.concat(q.a, u8, &.{ job.name, "id" }));
        try q.dir.deleteFile(q.io, job.name);
    }
    fn query(q: Queue, host: Str, out: *Io.Writer) !void {
        const pending = try q.jobs();
        if (pending.len == 0) return;
        try out.print("\nqueue on {s}:\njob\t\tuser\ttry\tsize\n", .{host});
        for (pending) |job| try out.print("{s}\t{s}\t{s}\t{d}\n", .{ job.id, job.user, job.attempt, job.size });
    }
};
test "local job records preserve binary data and exclude unpublished files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const q: Queue = .{ .io = t.io, .a = arena.allocator(), .dir = tmp.dir };
    try q.enqueue(.{ .origin = "test", .user = "nobody" }, 123, 1, "a\x00b");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "124.1", .data = "unfinished" });
    try t.expectError(error.PathAlreadyExists, q.enqueue(.{ .origin = "test", .user = "nobody" }, 123, 1, "other"));
    var out = Io.Writer.Allocating.init(q.a);
    try q.query("test", &out.writer);
    try t.expectEqualStrings("\nqueue on test:\njob\t\tuser\ttry\tsize\ntest123.1\tnobody\t0\t3\n", out.written());
    try q.remove((try q.jobs())[0]);
    try t.expectEqual(@as(usize, 0), (try q.jobs()).len);
}

fn process(io: Io, a: Alloc, root: Str, opt: Options, dev: Device, data: Str) !Str {
    const method = opt.process orelse dev.process;
    if (eq(method, "noproc")) return data;
    const generic = eq(method, "generic");
    var output = Io.Writer.Allocating.init(a);
    if (eq(method, "post") or (generic and std.mem.startsWith(u8, data, "%!"))) {
        try output.writer.writeAll("%!PS\n%%Patch from lp\n%%EndPatch from lp\n\n");
        try output.writer.writeAll(data);
    } else if (eq(method, "tr2post") or (generic and std.mem.startsWith(u8, data, "x T utf"))) {
        var args = try opt.post.clone(a);
        try args.appendSlice(a, &.{ "-P", "%%Patch from lp\n%%EndPatch from lp\n" });
        try tr2post.convertInput(io, a, root, args.items, data, &output.writer);
    } else if (eq(method, "ppost") or eq(method, "text2post") or (generic and std.mem.findScalar(u8, data, 0) == null and !std.mem.startsWith(u8, data, "%PDF-") and std.unicode.utf8ValidateSlice(data))) {
        var args = try opt.post.clone(a);
        try args.append(a, "-fCourier");
        var offset: f64 = 0.4;
        for (opt.post.items) |arg| if (std.mem.startsWith(u8, arg, "-x")) {
            offset += try std.fmt.parseFloat(f64, arg[2..]);
        };
        try args.append(a, try a.printSentinel("-x{d}", .{offset}, 0));
        if (opt.lines.len != 0) try args.append(a, try a.printSentinel("-l{s}", .{opt.lines}, 0));
        if (opt.font.len != 0) {
            var parts = std.mem.splitScalar(u8, opt.font, '.');
            const font = parts.next().?;
            if (font.len != 0) try args.append(a, try a.printSentinel("-f{s}", .{font}, 0));
            if (parts.next()) |size| try args.append(a, try a.printSentinel("-s{s}", .{size}, 0));
        }
        try args.appendSlice(a, &.{ "-P", "%%Patch from lp\n%%EndPatch from lp\n" });
        _ = try @import("text2post.zig").convert(io, a, root, null, args.items, data, &output.writer);
    } else return error.UnsupportedPrintProcessor;
    const pages = if (eq(method, "post") or std.mem.startsWith(u8, data, "%!")) opt.pages else "";
    const reverse = opt.reverse != has(dev.class, "reverse");
    if (reverse or pages.len != 0) {
        var result = Io.Writer.Allocating.init(a);
        try @import("postreverse.zig").reverse(a, output.written(), .{ .pages = pages, .forward = !reverse }, &result.writer);
        return result.written();
    }
    return output.written();
}
fn deliver(io: Io, dev: Device, data: Str, out: *Io.Writer) !void {
    const eot = has(dev.class, "sendEOT");
    if (eq(dev.output, "-") or eq(dev.output, "/dev/stdout")) {
        try out.writeAll(data);
        if (eot) try out.writeByte(4);
    } else {
        const f = try Io.Dir.cwd().createFile(io, dev.output, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, data);
        if (eot) try f.writeStreamingAll(io, "\x04");
    }
}
fn stdin(io: Io, a: Alloc) !Str {
    var buf: [8192]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buf);
    return reader.interface.allocRemaining(a, .unlimited);
}
fn listProcesses(io: Io, a: Alloc, lib: Io.Dir, out: *Io.Writer) !void {
    const dir = try lib.openDir(io, "process", .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (entry.kind == .file) {
        try names.append(a, try a.dupe(u8, entry.name));
    };
    std.mem.sort(Str, names.items, {}, struct {
        fn less(_: void, x: Str, y: Str) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (names.items) |name| try out.print("{s}\n", .{name});
}
pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, args: Args, out: *Io.Writer) !u8 {
    return submit(io, gpa, env, args, out, null);
}

// Incoming jobs supply bytes directly. Never treat a remote argument as a local
// input path, reprocess remote ditroff requests or relay them to another host.
pub fn submit(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, args: Args, out: *Io.Writer, received: ?Str) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse ".";
    const windows = @import("builtin").os.tag == .windows;
    var hostbuf: [if (windows) 0 else std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname: Str = if (windows) env.get("COMPUTERNAME") orelse "gnot" else std.posix.gethostname(&hostbuf) catch "gnot";
    const host = env.get("sysname") orelse hostname[0 .. std.mem.findScalar(u8, hostname, '.') orelse hostname.len];
    var opt: Options = .{ .origin = host, .user = env.get("user") orelse env.get("USER") orelse env.get("USERNAME") orelse "none", .dest = env.get("LPDEST") orelse "", .process = env.get("LPPROC") };
    if (received != null) opt.user = "daemon";
    const files = args[try opt.parse(a, args)..];
    if (received != null) {
        if (files.len != 0 or opt.reset or !component(opt.dest) or eq(opt.dest, "?")) return error.InvalidRequest;
        opt.process = "noproc";
    }
    const libpath = try std.fs.path.join(a, &.{ root, "lp" });
    const lib = try Io.Dir.cwd().openDir(io, libpath, .{});
    defer lib.close(io);
    if (eq(opt.process orelse "", "?")) {
        try listProcesses(io, a, lib, out);
        return 0;
    }
    if (opt.dest.len == 0) opt.dest = std.mem.trim(u8, lib.readFileAlloc(io, "default", a, .limited(4096)) catch "", " \r\t\n");
    if (opt.dest.len == 0) {
        std.debug.print("Set environment variable LPDEST or use the\n'-d printer' option to set the destination.\n", .{});
        return 1;
    }
    var locations = std.mem.splitScalar(u8, opt.dest, '/');
    while (locations.next()) |part| opt.dest = part;
    const list = eq(opt.dest, "?");
    const devices = try lib.readFileAlloc(io, "devices", a, .unlimited);
    if (list) try out.writeAll("device       location  host                 class\n");
    var lines = std.mem.tokenizeScalar(u8, devices, '\n');
    const dev = while (lines.next()) |line| {
        const candidate = Device.parse(line) orelse continue;
        if (list) try out.print("{s:<12} {s:<9} {s:<20} {s}\n", .{ candidate.name, candidate.location, candidate.host, candidate.class }) else if (eq(opt.dest, candidate.name)) break candidate;
    } else {
        if (list) return 0;
        std.debug.print("device {s} is not in {s}/devices\n", .{ opt.dest, libpath });
        return 1;
    };
    if (received != null and (!eq(dev.host, host) or !eq(dev.spooler, "generic") or eq(dev.status, "lpd"))) return error.InvalidRequest;
    if (opt.kill or opt.query) {
        const method = if (opt.kill) dev.kill else dev.status;
        if (eq(method, "-")) {
            std.debug.print("{s} option not available on {s}\n", .{ if (opt.kill) "kill" else "queue status", dev.name });
            return 1;
        }
        if (eq(method, "lpd")) {
            var request: Request = .{ .printer = dev.output, .origin = opt.origin, .user = opt.user, .query = opt.query };
            if (opt.kill) request.kill = if (files.len > 0) files[0] else return error.Usage;
            try request.send(io, a, dev.host, "", out);
            return 0;
        }
        if (!eq(method, "generic")) return error.UnsupportedQueueOperation;
    } else if (eq(dev.spooler, "-")) {
        std.debug.print("spooler does not exist for {s}\n", .{dev.name});
        return 1;
    }
    const direct = !opt.kill and !opt.query and eq(dev.spooler, "nospool");
    const bsd = !opt.kill and !opt.query and eq(dev.spooler, "lpdspool");
    const remote = !direct and !bsd and !eq(dev.host, host);
    if (remote and (opt.kill or opt.query)) {
        const line = try a.print("-d{s} -{c}", .{ dev.name, if (opt.kill) @as(u8, 'k') else @as(u8, 'q') });
        const ids = if (!opt.kill) "" else if (files.len == 0) received orelse try stdin(io, a) else try std.mem.join(a, " ", files);
        try (Request{ .options = line }).send(io, a, dev.host, ids, out);
        return 0;
    }
    var q: ?Queue = null;
    defer if (q) |queue| queue.dir.close(io);
    if (!direct and !remote and !bsd) {
        const path = try std.fs.path.join(a, &.{ "queue", dev.name });
        if (!opt.kill and !opt.query) {
            if (!eq(dev.spooler, "generic")) return error.UnsupportedSpooler;
            if (received == null) try out.print("{s} {s}\n", .{ host, dev.host });
            try lib.createDirPath(io, path);
        }
        const dir = lib.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        q = .{ .io = io, .a = a, .dir = dir };
        if (opt.kill) {
            var ids = std.mem.tokenizeAny(u8, if (files.len == 0) received orelse try stdin(io, a) else try std.mem.join(a, " ", files), " \t\n\r");
            const jobs = try q.?.jobs();
            while (ids.next()) |id| for (jobs) |job| {
                if (!eq(job.id, id)) continue;
                try q.?.remove(job);
                try out.print("{s} removed from {s} queue on {s}\n", .{ id, dev.name, host });
                break;
            };
            return 0;
        }
        if (opt.query) {
            try q.?.query(host, out);
            return 0;
        }
    }
    if (opt.reset) {
        if (q == null or !eq(dev.daemon, "psdev")) return error.UnsupportedDaemonRestart;
        try release(io, q.?.dir);
        try drain(q.?, lib, root, dev, out);
        return 0;
    }
    const inputs: Args = if (files.len == 0) &.{"-"} else files;
    var serial: u32 = undefined;
    io.random(std.mem.asBytes(&serial));
    for (inputs, 1..) |file, index| {
        var buf = std.heap.ArenaAllocator.init(gpa);
        defer buf.deinit();
        const b = buf.allocator();
        const input = received orelse if (eq(file, "-")) try stdin(io, b) else try Io.Dir.cwd().readFileAlloc(io, file, b, .unlimited);
        const data = try process(io, b, root, opt, dev, input);
        if (bsd) {
            const request: Request = .{ .printer = dev.output, .origin = opt.origin, .user = opt.user, .kind = 'f' };
            try request.send(io, b, dev.host, data, out);
        } else if (remote) {
            if (!component(opt.origin) or !component(opt.user)) return error.InvalidOwner;
            const line = try b.print("-d{s} -pnoproc -M{s} -u{s}", .{ dev.name, opt.origin, opt.user });
            try (Request{ .options = line }).send(io, b, dev.host, data, out);
        } else if (q) |queue| try queue.enqueue(opt, serial, index, data) else try deliver(io, dev, data, out);
    }
    if (!opt.queue_only and q != null and !eq(dev.daemon, "-")) {
        if (eq(dev.daemon, "psdev")) {
            try drain(q.?, lib, root, dev, out);
            return 0;
        }
        std.debug.print("lp: queued for {s}, daemon {s} requires manual start\n", .{ dev.name, dev.daemon });
    }
    return 0;
}

// The queue owner keeps an exclusive descriptor while delivering. Standalone
// LOCK also leaves a durable record for an rc script to release with UNLOCK.
fn claim(io: Io, dir: Io.Dir, path: Str, host: Str, pid: Str) !Io.File {
    if (!component(host)) return error.InvalidOwner;
    _ = try std.fmt.parseInt(u32, pid, 10);
    const file = try dir.createFile(io, path, .{ .exclusive = true, .lock = .exclusive, .lock_nonblocking = true });
    errdefer {
        file.close(io);
        dir.deleteFile(io, path) catch {};
    }
    for ([_]Str{ host, " ", pid, "\n" }) |piece| try file.writeStreamingAll(io, piece);
    return file;
}
fn release(io: Io, dir: Io.Dir) !void {
    const file = dir.openFile(io, "LOCK", .{ .mode = .read_write, .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    file.close(io);
    try dir.deleteFile(io, "LOCK");
}
pub fn lock(io: Io, args: Args, unlock: bool) !u8 {
    if (unlock) {
        if (args.len != 1) return error.Usage;
        const dir = try Io.Dir.cwd().openDir(io, args[0], .{});
        defer dir.close(io);
        try release(io, dir);
    } else {
        if (args.len != 3) return error.Usage;
        const file = claim(io, .cwd(), args[0], args[1], args[2]) catch |err| switch (err) {
            error.PathAlreadyExists, error.WouldBlock => return 1,
            else => return err,
        };
        file.close(io);
    }
    return 0;
}
fn drain(q: Queue, lib: Io.Dir, root: Str, dev: Device, out: *Io.Writer) !void {
    if (!eq(dev.sched, "FIFO")) return error.UnsupportedScheduler;
    const file = claim(q.io, q.dir, "LOCK", dev.host, "0") catch |err| switch (err) {
        error.PathAlreadyExists, error.WouldBlock => return,
        else => return err,
    };
    defer {
        file.close(q.io);
        q.dir.deleteFile(q.io, "LOCK") catch {};
    }
    const perm = try std.fs.path.join(q.a, &.{ "perm", dev.name });
    const denied = lib.readFileAlloc(q.io, perm, q.a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const jobs = try q.jobs();
    for (jobs) |job| {
        var users = std.mem.tokenizeAny(u8, denied, " \r\n\t");
        while (users.next()) |user| if (eq(user, job.user)) return error.PrintPermissionDenied;
        const path = try std.fs.path.join(q.a, &.{ root, "lp", "queue", dev.name, job.name });
        const arg = try q.a.dupeSentinel(u8, path, 0);
        var output = Io.Writer.Allocating.init(q.a);
        defer output.deinit();
        if (try @import("psdownload.zig").run(q.io, q.a, root, &.{ "-f", "-mfontmap", "-plw+", "--", arg }, false, &output.writer) != 0) return error.PrintFailed;
        try deliver(q.io, dev, output.written(), out);
        try out.flush();
        try q.remove(job);
    }
}
