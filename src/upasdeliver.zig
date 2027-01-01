// upas/filterkit/deliver.c and common/appendfiletombox.c.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const fio = @import("fileio.zig");
const fmt = @import("format.zig");
const Syslog = @import("diagnostics.zig").Syslog;
const errorText = @import("metadata.zig").errorText;

// syslock uses one persistent L.mbox per directory. Hold an advisory
// lock on the file in place of Plan 9's DMEXCL bit.
pub fn lockMailbox(io: Io, path: Str) !Io.File {
    const cwd = Io.Dir.cwd();
    for (0..600) |_| {
        if (cwd.openFile(io, path, .{ .lock = .exclusive, .lock_nonblocking = true })) |file| {
            return file;
        } else |err| switch (err) {
            error.FileNotFound => {
                const file = cwd.createFile(io, path, .{ .exclusive = true, .lock = .exclusive, .lock_nonblocking = true }) catch |why| switch (why) {
                    error.PathAlreadyExists => continue,
                    else => return why,
                };
                if (@import("builtin").os.tag != .windows) {
                    errdefer file.close(io);
                    try file.setPermissions(io, .fromMode(0o666));
                }
                return file;
            },
            error.WouldBlock => try Io.sleep(io, .fromMilliseconds(500), .awake),
            else => return err,
        }
    }
    return error.LockTimeout;
}

// C fill() writes the consumed prefix, then one pending space, then
// refills the buffer. A From match anywhere on a line schedules that
// space. Multiple matches before a refill still add only one space.
pub fn append(in: *Io.Reader, out: *Io.Writer, buf: []u8) !usize {
    var pos: usize = 0;
    var end: usize = 0;
    var last: u8 = 0;
    var total: usize = 0;
    var pending = false;
    var scanning = true;
    while (true) {
        if (end - pos < 5) {
            if (pos != 0) {
                try out.writeAll(buf[0..pos]);
                last = buf[pos - 1];
                total += pos;
            }
            if (pending) {
                try out.writeByte(' ');
                last = ' ';
                total += 1;
                pending = false;
            }
            end -= pos;
            @memmove(buf[0..end], buf[pos..][0..end]);
            pos = 0;
            var vec = [_][]u8{buf[end..]};
            end += in.readVec(&vec) catch |err| switch (err) {
                error.EndOfStream => 0,
                else => return err,
            };
            if (end == 0) break;
            if (end < 5) {
                pos = end;
                continue;
            }
        }
        if (!scanning) {
            if (std.mem.findScalarPos(u8, buf[0..end], pos, '\n')) |i| {
                pos = i + 1;
                scanning = true;
            } else pos = end;
        } else if (std.mem.eql(u8, buf[pos..][0..5], "From ")) {
            pending = true;
            scanning = false;
        } else pos += 1;
    }
    const extra: usize = if (last == '\n') 1 else 2;
    try out.writeAll("\n\n"[0..extra]);
    try out.flush();
    return total + extra;
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, args: []const [:0]const u8) !u8 {
    var rest = args;
    // ARGBEGIN has no cases, so unknown flags are consumed.
    while (rest.len != 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const opt = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, opt, "--")) break;
    }
    if (rest.len != 3) {
        std.debug.print("usage: {s} recipient fromaddr-file mbox\n", .{name});
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const from = try @import("upaslist.zig").readAddresses(io, alloc, rest[1]);
    if (from.len == 0) {
        std.debug.print("{s}: missing from address\n", .{name});
        return 1;
    }
    const mailbox = rest[2];
    const lockpath = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(mailbox) orelse "", "L.mbox" });
    var cache: @import("environment.zig").Cache = .{};
    var log = Syslog{ .host = cache.sysname(env), .root = env.get("PLAN9") orelse "." };
    defer log.deinit(io);
    const reg: fmt.Registry = .{};
    var stamp: [30]u8 = undefined;
    const bytes = blk: {
        const lock: ?Io.File = lockMailbox(io, lockpath) catch |err| fallback: {
            if (err == error.Canceled) return err;
            if (err == error.LockTimeout) break :fallback null;
            log.syslog(io, &reg, false, "mail", "lock error: %s: %s", &.{ .{ .str = lockpath }, .{ .str = errorText(err) } });
            break :fallback null;
        };
        defer if (lock) |f| f.close(io);
        const file = fio.p9open(io, .cwd(), mailbox, fio.OWRITE) catch |err| {
            std.debug.print("{s}: opening mailbox: {s}\n", .{ name, errorText(err) });
            return 1;
        };
        defer file.close(io);
        const now = @import("calendar.zig").ctime(io, env.get("timezone"), &stamp, Io.Timestamp.now(io, .real).toSeconds());
        stamp[28] = 0;
        var in = Io.File.stdin().readerStreaming(io, &.{});
        var out = file.writerStreaming(io, &.{});
        const buf = try alloc.alloc(u8, 64 * 1024);
        break :blk deliver(io, file, &in.interface, &out.interface, buf, from[0], std.mem.sliceTo(now, 0)) catch |err| {
            const why: anyerror = out.err orelse (in.err orelse err);
            std.debug.print("{s}: writing mailbox: {s}\n", .{ name, errorText(why) });
            return 1;
        };
    };
    const recipient = if (std.mem.findScalarLast(u8, rest[0], '!')) |i| rest[0][i + 1 ..] else rest[0];
    log.syslog(io, &reg, false, "mail", "delivered %s From %s %s (%s) %d", &.{
        .{ .str = recipient }, .{ .str = from[0] }, .{ .str = std.mem.sliceTo(&stamp, 0) }, .{ .str = rest[0] }, .{ .int = @intCast(bytes) },
    });
    return 0;
}

fn deliver(io: Io, file: Io.File, in: *Io.Reader, out: *Io.Writer, buf: []u8, sender: Str, now: Str) !usize {
    _ = try fio.p9seek(file, 0, .end);
    _ = try fmt.fprint(io, file, "From %s %s\n", &.{ .{ .str = sender }, .{ .str = now } });
    _ = try fio.p9seek(file, 0, .end);
    return append(in, out, buf);
}

test "appendfiletombox inserts a pending space at refill and counts trailing newlines" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    for ([_]struct { Str, Str }{
        .{ "", "\n\n" },
        .{ "x\n", "x\n\n" },
        .{ "a\x00b", "a\x00b\n\n" },
        .{ "From foo", "From foo \n\n" },
        .{ "From \nabc", "From \n abc\n\n" },
        .{ "Some From text\nFrom more\n", "Some From text\nFrom more\n \n\n" },
    }) |case| {
        var input = Io.Reader.fixed(case[0]);
        var storage: [128]u8 = undefined;
        var output = Io.Writer.fixed(&storage);
        try t.expectEqual(case[1].len, try append(&input, &output, &buf));
        try t.expectEqualStrings(case[1], output.buffered());
    }
}
