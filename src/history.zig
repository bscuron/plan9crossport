const std = @import("std");
const cal = @import("calendar.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;
const day = 86400;
const cwd = Io.Dir.cwd;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn usage(hist: bool) u8 {
    std.debug.print("{s}", .{if (hist) "usage: hist [-bdfuv] [-s yyyymmdd] files\n" else "usage: yesterday [-cd] [-[[yy]yy]mm]dd] [-n daysago] file ...\n"});
    return @intFromBool(!hist);
}
fn stamp(a: Alloc, t: cal.Civil) !Str {
    return std.fmt.allocPrint(a, "{d}/{d:0>2}{d:0>2}", .{ t.year, t.month, t.day });
}
fn explicit(a: Alloc, t: cal.Civil, date: Str) !Str {
    if (std.mem.findNone(u8, date, "0123456789") != null) return error.InvalidDate;
    return switch (date.len) {
        1, 2 => std.fmt.allocPrint(a, "{d}/{d:0>2}{s:0>2}", .{ t.year, t.month, date }),
        4 => std.fmt.allocPrint(a, "{d}/{s}", .{ t.year, date }),
        6 => std.fmt.allocPrint(a, "{d}{s}/{s}", .{ @divTrunc(t.year, 100), date[0..2], date[2..] }),
        8 => std.fmt.allocPrint(a, "{s}/{s}", .{ date[0..4], date[4..] }),
        else => error.InvalidDate,
    };
}
fn system(a: Alloc, env: *const Env, hist: bool) !Str {
    if (hist) if (env.get("sysname")) |n| if (n.len != 0) return n;
    if (@import("builtin").os.tag == .windows) return env.get("COMPUTERNAME") orelse "gnot";
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&buf) catch return "gnot";
    return a.dupe(u8, if (hist) std.mem.sliceTo(host, '.') else host);
}
const Store = struct {
    io: Io,
    a: Alloc,
    zone: ?Str,
    root: Str,
    base: Str,
    out: *Io.Writer,
    now: i64,
    verbose: bool = false,
    utc: bool = false,
    force: bool = false,
    diff: bool = false,
    blank: bool = false,
    fn civil(s: Store, seconds: i64) cal.Civil {
        return cal.Civil.fromSeconds(seconds, cal.Zone.local(s.io, s.zone, seconds));
    }
    fn latest(s: Store) !Str {
        const year = try std.fmt.allocPrint(s.a, "{s}/{d}", .{ s.root, s.civil(s.now).year });
        const dir = try cwd().openDir(s.io, year, .{ .iterate = true });
        defer dir.close(s.io);
        var best: ?Str = null;
        var time: i96 = std.math.minInt(i96);
        var it = dir.iterate();
        while (try it.next(s.io)) |entry| {
            const st = dir.statFile(s.io, entry.name, .{}) catch continue;
            if (st.kind != .directory or st.mtime.nanoseconds < time) continue;
            if (st.mtime.nanoseconds == time and best != null and std.mem.lessThan(u8, best.?, entry.name)) continue;
            time = st.mtime.nanoseconds;
            best = try s.a.dupe(u8, entry.name);
        }
        return std.fs.path.join(s.a, &.{ year, best orelse return error.NoDumps });
    }
    fn compare(s: Store, old: Str, new: Str) !u8 {
        return @import("diff.zig").run(s.io, s.a, &.{ if (s.blank) "-cb" else "-c", try s.a.dupeSentinel(u8, old, 0), try s.a.dupeSentinel(u8, new, 0) }, s.out);
    }
    // Dump trees mirror paths relative to a volume root. A Windows drive
    // or UNC share cannot appear as a component inside the dated directory.
    fn savedPath(s: Store, dump: Str, path: Str) !Str {
        const root = std.fs.path.parsePath(path).root;
        return std.fs.path.join(s.a, &.{ dump, path[root.len..] });
    }
    fn restore(s: Store, dump: Str, file: Str, mode: u8) !u8 {
        const path = try std.fs.path.resolve(s.a, &.{ s.base, file });
        const saved = try s.savedPath(dump, path);
        switch (mode) {
            'c', 'C' => {
                if (mode == 'C') {
                    const old = try cwd().readFileAlloc(s.io, saved, s.a, .unlimited);
                    if (cwd().readFileAlloc(s.io, path, s.a, .unlimited)) |new| {
                        if (eq(old, new)) return 0;
                    } else |err| if (err != error.FileNotFound) return err;
                }
                try s.out.print("cp {s} {s}\n", .{ saved, path });
                try s.out.flush();
                try cwd().copyFile(saved, cwd(), path, s.io, .{});
            },
            'd' => {
                try s.out.print("diff -c {s} {s}\n", .{ saved, path });
                return s.compare(saved, path);
            },
            else => try s.out.print("{s}\n", .{saved}),
        }
        return 0;
    }
    fn record(s: Store, name: Str, st: Io.File.Stat) !void {
        var buf: [64]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        const sec = st.mtime.toSeconds();
        _ = try cal.formatDate(sec, if (s.utc) .{} else cal.Zone.local(s.io, s.zone, sec), &out);
        try s.out.print("{s} {s} {d}\n", .{ std.mem.trimEnd(u8, out.buffered()[4..], "\n"), name, st.size });
    }
    fn start(s: Store, date: Str) !i64 {
        if ((date.len != 6 and date.len != 8) or std.mem.findNone(u8, date, "0123456789") != null) {
            std.debug.print("bad start time: {s}\n", .{date});
            return s.now;
        }
        var y = try std.fmt.parseInt(i64, date[0 .. date.len - 4], 10);
        if (date.len == 6) y += if (y < 70) @as(i64, 2000) else 1900;
        const target = y * 10000 + try std.fmt.parseInt(i64, date[date.len - 4 ..], 10);
        var t: i64 = 0;
        var step: i64 = 3600 * day;
        for (0..50) |_| {
            const c = s.civil(t + step);
            const value = c.year * 10000 + @as(i64, @intCast(c.month)) * 100 + c.day;
            if (target > value) t += step else step = @divTrunc(step, 2);
            if (step == 0) break;
        }
        return t + day / 2;
    }
    fn before(s: Store, path: Str, time: i64) !?Str {
        if (s.verbose) try s.out.print("{d} lastbefore {s}\n", .{ time, path });
        var modified: i64 = 0;
        for (0..10) |offset| {
            const suffix = try stamp(s.a, s.civil(time - @as(i64, @intCast(offset)) * day));
            const dir = try std.fs.path.join(s.a, &.{ s.root, suffix });
            const found = cwd().statFile(s.io, dir, .{}) catch null;
            if (found) |info| modified = info.mtime.toSeconds();
            if (found == null or modified > time) {
                if (s.verbose) try s.out.print("{d} earlier {s}\n", .{ modified, dir });
                continue;
            }
            var best = dir;
            var i: usize = 1;
            while (true) : (i += 1) {
                const later = try std.fmt.allocPrint(s.a, "{s}{d}", .{ dir, i });
                const st = cwd().statFile(s.io, later, .{}) catch break;
                if (st.mtime.toSeconds() > time) break;
                if (s.verbose) try s.out.print("{d} later {s}\n", .{ st.mtime.toSeconds(), later });
                best = later;
            }
            return try s.savedPath(best, path);
        }
        return null;
    }
    fn history(s: Store, file: Str, date: ?Str) !void {
        var newer: ?Str = null;
        if (cwd().statFile(s.io, file, .{})) |st| {
            try s.record(file, st);
            newer = file;
        } else |_| std.debug.print("history: warning: {s} does not exist\n", .{file});
        const year = try std.fmt.allocPrint(s.a, "{s}/{d}/", .{ s.root, s.civil(s.now).year });
        cwd().access(s.io, year, .{}) catch return s.out.print("cannot access {s}\n", .{year});
        const path = try std.fs.path.resolve(s.a, &.{ s.base, file });
        var time = if (date) |arg| try s.start(arg) else s.now;
        var scan = time;
        var missing = false;
        while (try s.before(path, scan)) |name| {
            const info = cwd().statFile(s.io, name, .{}) catch null;
            if (info == null or info.?.mtime.toSeconds() >= time) {
                if (info == null and !s.force) return;
                if (info == null and !missing) {
                    try s.out.print("removed {s}\n", .{name});
                    missing = true;
                }
                scan -= day / 2;
                if (s.verbose) try s.out.print("backup {d}, {d}\n", .{ if (info) |v| v.mtime.toSeconds() else time + 1, scan });
                continue;
            }
            if (s.diff and newer != null) {
                if (s.verbose) try s.out.print("diff {s} {s}\n", .{ newer.?, name });
                _ = try s.compare(name, newer.?);
            }
            try s.record(name, info.?);
            time = info.?.mtime.toSeconds();
            scan = time;
            newer = name;
            missing = false;
        }
    }
};
pub fn run(io: Io, gpa: Alloc, env: *const Env, hist: bool, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try system(a, env, hist);
    const short = if (eq(host, "amsterdam") or (hist and std.mem.startsWith(u8, host, "amsterdam"))) "am" else host;
    var s = Store{ .io = io, .a = a, .zone = env.get("timezone"), .root = try std.fs.path.join(a, &.{ "/dump", short }), .base = try std.process.currentPathAlloc(io, a), .out = out, .now = Io.Timestamp.now(io, .real).toSeconds() };
    var args = argv;
    var mode: u8 = 0;
    var date: ?Str = null;
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        const flags = args[0][1..];
        args = args[1..];
        if (eq(flags, "-")) break;
        if (hist) {
            for (flags, 0..) |c, i| switch (c) {
                'v' => s.verbose = true,
                'f' => s.force = true,
                'b' => s.blank = true,
                'd' => s.diff = true,
                'u' => s.utc = true,
                's' => {
                    if (i + 1 < flags.len) date = flags[i + 1 ..] else if (args.len > 0) {
                        date = args[0];
                        args = args[1..];
                    }
                    break;
                },
                else => return usage(hist),
            };
        } else if (flags.len == 1 and std.mem.findScalar(u8, "cdC", flags[0]) != null) mode = flags[0] else if (std.mem.startsWith(u8, flags, "n")) {
            var value = flags[1..];
            if (value.len == 0) {
                if (args.len == 0) return usage(false);
                value = args[0];
                args = args[1..];
            }
            const count = std.fmt.parseInt(i32, value, 10) catch return usage(false);
            date = try stamp(a, s.civil(s.now - @as(i64, count) * day));
        } else date = explicit(a, s.civil(s.now), flags) catch return usage(false);
    }
    if (args.len == 0) return usage(hist);
    if (hist) {
        for (args) |name| try s.history(name, date);
        return 0;
    }
    if (!eq(short, "am")) cwd().access(io, s.root, .{}) catch {
        std.debug.print("no dumps on {s}\n", .{host});
        return 1;
    };
    const dump = if (date) |part| try std.fs.path.join(a, &.{ s.root, part }) else try s.latest();
    var status: u8 = 0;
    for (args) |name| status = try s.restore(dump, name, mode);
    return status;
}
test "dump date selection includes abbreviated dates and individual versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const date = cal.Civil.fromSeconds(1704067200, .{});
    for ([_]Str{ "1", "01", "0101", "240101", "20240101" }) |arg| try std.testing.expectEqualStrings("2024/0101", try explicit(a, date, arg));
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    const now = Io.Timestamp.now(io, .real).toSeconds();
    var out = Io.Writer.Allocating.init(a);
    const s = Store{ .a = a, .io = io, .root = root, .base = root, .out = &out.writer, .zone = null, .now = now };
    const first = try stamp(a, s.civil(now));
    const second = try std.mem.concat(a, u8, &.{ first, "1" });
    try tmp.dir.createDirPath(io, first);
    try tmp.dir.createDirPath(io, second);
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expectEqualStrings("dump\\users\\example", try s.savedPath("dump", "C:\\users\\example"));
        try std.testing.expectEqualStrings("dump\\example", try s.savedPath("dump", "//server/share/example"));
    }
    const result = (try s.before("/example", now + 10)).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, second, "example" }), result);
}
