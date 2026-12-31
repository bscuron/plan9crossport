const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const vt = @import("venti.zig");
const vac = @import("vac.zig");
const Destination = @import("archive.zig").Destination;
const value = @import("services.zig").value;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn prefix(a: Str, b: Str) bool {
    return a.len < b.len and b[a.len] == '/' and std.mem.startsWith(u8, b, a);
}

pub fn archiveScore(io: Io, path: Str) !vt.Score {
    if (std.mem.startsWith(u8, path, "vac:")) return vt.parse(path);
    var buf: [128]u8 = undefined;
    const record = std.mem.trim(u8, try Io.Dir.cwd().readFile(io, path, &buf), " \n\r\t");
    if (!std.mem.startsWith(u8, record, "vac:")) return error.NotVac;
    return vt.parse(record);
}

const Extract = struct {
    a: Alloc,
    io: Io,
    client: *vt.Client,
    out: *Io.Writer,
    filters: Args = &.{},
    found: []bool = &.{},
    table: bool = false,
    stdout: bool = false,
    verbose: bool = false,
    times: bool = false,
    total: u64 = 0,
    skipped: u64 = 0,
    diff: bool = false,
    zone: Str = "",

    fn selected(x: *Extract, name: Str) bool {
        var match = x.filters.len == 0;
        for (x.filters, x.found) |target, *found| {
            if (eq(name, target)) {
                found.* = true;
                match = true;
            } else if (prefix(name, target) or prefix(target, name)) match = true;
        }
        return match;
    }

    fn detail(x: *Extract, item: vac.Iterator.Item, name: Str) !void {
        const d = item.dir;
        var bits = "-----------".*;
        if (d.isDir()) bits[0] = 'd' else if (d.mode & (1 << 21) != 0) bits[0] = 'D' else if (d.mode & (1 << 22) != 0) bits[0] = 'P' else if (d.mode & (1 << 12) != 0) bits[0] = 'a';
        if (d.mode & vac.symlink != 0) bits[1] = 'L' else if (d.mode & (1 << 13) != 0) bits[1] = 'l';
        for ("rwxrwxrwx", 0..) |ch, i| if (d.mode & (@as(u32, 256) >> @intCast(i)) != 0) {
            bits[i + 2] = ch;
        };
        try x.out.print("{s} {s:<10} {s:<10} {d:>11} ", .{ bits, d.uid, d.gid, if (d.isDir()) 0 else item.data.size });
        try @import("calendar.zig").archiveTime(x.out, x.zone, d.mtime);
        try x.out.print(" {s}\n", .{name});
    }

    fn restore(x: *Extract, item: vac.Iterator.Item, dest: ?*Destination) !void {
        var file = try vt.File.open(x.a, x.client, item.data, vac.max_block);
        defer file.close(x.a);
        if (x.stdout) {
            try file.copy(x.out);
            x.total +|= item.data.size;
            return;
        }
        const d = dest.?;
        var buf: [8192]u8 = undefined;
        var output = d.file.?.file.writerStreaming(x.io, &buf);
        const old = if (x.diff) d.dir.openFile(x.io, item.dir.name, .{ .follow_symlinks = false }) catch null else null;
        defer if (old) |existing| existing.close(x.io);
        if (old) |existing| {
            const block = try x.a.alloc(u8, item.data.dsize);
            defer x.a.free(block);
            var offset: u64 = 0;
            while (offset < item.data.size) {
                const slice = block[0..@min(block.len, item.data.size - offset)];
                const n = try existing.readPositionalAll(x.io, slice, offset);
                if (n == slice.len and std.mem.eql(u8, &vt.score(vt.truncate(0, slice)), &try file.blockScore(offset / item.data.dsize))) {
                    x.skipped +|= n;
                } else {
                    if (try file.readAt(offset, slice) != slice.len) return error.TruncatedFile;
                    x.total +|= slice.len;
                }
                try output.interface.writeAll(slice);
                offset += slice.len;
            }
        } else {
            try file.copy(&output.interface);
            x.total +|= item.data.size;
        }
        try output.flush();
        try d.finish(x.io, if (x.times) item.dir.mtime else null, false);
    }

    fn walk(x: *Extract, dir: vac.Pair, path: Str, depth: u16) !void {
        if (depth > 256) return error.DirectoryTooDeep;
        var it = try vac.Iterator.init(x.a, x.client, dir);
        defer it.deinit();
        while (try it.next()) |item| {
            const d = item.dir;
            const name = if (path.len == 0) try x.a.dupe(u8, d.name) else try std.fmt.allocPrint(x.a, "{s}/{s}", .{ path, d.name });
            defer x.a.free(name);
            if (!x.selected(name)) continue;
            const suffix: Str = if (d.isDir()) "/" else "";
            if (x.table and x.verbose) try x.detail(item, name) else if (x.table) try x.out.print("{s}{s}\n", .{ name, suffix }) else if (x.verbose) std.debug.print("{s}{s}\n", .{ name, suffix });
            if (d.mode & vac.special != 0) {
                if (!x.table) std.debug.print("warning: ignoring special file {s}\n", .{name});
                continue;
            }
            var dest: ?Destination = null;
            defer if (dest) |*p| p.close(x.io);
            if (!x.stdout and !x.table) {
                const permissions: Io.File.Permissions = if (@import("builtin").os.tag == .windows) (if (d.isDir()) .default_dir else .default_file) else .fromMode(@intCast((d.mode & 0o777) | @as(u32, if (d.isDir()) 0o700 else 0)));
                dest = try Destination.open(x.io, name, d.isDir(), permissions, false);
            }
            if (item.children) |children| {
                try x.walk(children, name, depth + 1);
                if (x.times and dest != null) try dest.?.dir.setTimestamps(x.io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, d.mtime) * std.time.ns_per_s } } });
            } else if (!x.table) try x.restore(item, if (dest) |*d2| d2 else null);
        }
    }
};

pub fn unvac(io: Io, a: Alloc, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var session: vt.Session = undefined;
    var x = Extract{ .a = a, .io = io, .client = &session.client, .out = out };
    var host = env.get("venti");
    var debug = false;
    var stats = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'd' => x.diff = true,
            't' => x.table = true,
            'T' => x.times = true,
            'v' => x.verbose = true,
            'V' => debug = true,
            's' => stats = true,
            'c' => x.stdout = true,
            'h' => {
                host = try value(arg[end..], &args);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len == 0 or (x.diff and x.stdout)) return error.Usage;
    if (x.table and x.verbose) x.zone = Io.Dir.cwd().readFileAlloc(io, env.get("timezone") orelse "/etc/localtime", a, .limited(65536)) catch "";
    defer a.free(x.zone);
    const link = try archiveScore(io, args[0]);
    x.filters = args[1..];
    x.found = try a.alloc(bool, x.filters.len);
    defer a.free(x.found);
    @memset(x.found, false);
    try session.connect(io, host orelse return error.NoVentiAddress);
    defer session.close(io);
    session.client.debug = debug;
    const dir = try vac.Pair.open(x.client, link);
    try x.walk(dir, "", 0);
    var status: u8 = 0;
    for (x.found, x.filters) |found, name| if (!found) {
        std.debug.print("warning: didn't find {s}\n", .{name});
        status = 1;
    };
    if (stats) std.debug.print("{d} bytes read, {d} bytes skipped\n", .{ x.total, x.skipped });
    return status;
}
