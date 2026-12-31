// Plan 9's process scripts share a table. The signal commands only print
// shell commands for inspection, and never issue a signal themselves.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Command = @import("command.zig").Command;
const windows = @import("builtin").os.tag == .windows;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn state(status: Str, channel: Str) Str {
    if (!eq(status, channel) and !eq(channel, "?") and !eq(channel, "-")) return channel;
    if (status.len == 0) return status;
    return switch (status[0]) {
        'D' => "Spinwait",
        'I' => "Idle",
        'J' => "Jail",
        'R' => "Ready",
        'O' => "Running",
        'S' => "Sleep",
        'T' => "Stopped",
        'Z' => "Zombie",
        'W' => "Fault",
        'X' => "Moribund",
        else => status,
    };
}
fn duration(a: Alloc, t: Str) !Str {
    const s = if (t.len >= 3 and t[t.len - 3] == '.') t[0 .. t.len - 3] else t;
    var it = std.mem.splitScalar(u8, s, ':');
    const h = it.next() orelse return s;
    const m = it.next() orelse return s;
    const sec = it.next() orelse return s;
    const hours = std.fmt.parseInt(u32, h, 10) catch return s;
    const mins = std.fmt.parseInt(u32, m, 10) catch return s;
    return std.fmt.allocPrint(a, "{d}:{s}", .{ @as(u64, hours) * 60 + mins, sec });
}

const Row = struct {
    pid: u32,
    cols: [7]Str,
    fn less(_: void, l: Row, r: Row) bool {
        return l.pid < r.pid;
    }
    fn parse(a: Alloc, line: Str, all: bool) !?Row {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const user = words.next() orelse return null;
        const id = words.next() orelse return null;
        const pid = std.fmt.parseInt(u32, id, 10) catch return null;
        var start = words.next() orelse return null;
        if (start.len == 3 and std.ascii.isUpper(start[0]) and std.ascii.isLower(start[1]) and std.ascii.isLower(start[2])) {
            start = try std.fmt.allocPrint(a, "{s}-{s}", .{ start, words.next() orelse return null });
        } else if (start.len >= 8 and start[start.len - 3] == ':' and start[start.len - 6] == ':') start = start[0 .. start.len - 3];
        const cpu = try duration(a, words.next() orelse return null);
        const mem = try std.fmt.allocPrint(a, "{s}K", .{words.next() orelse return null});
        const status = words.next() orelse return null;
        const channel = words.next() orelse return null;
        var name = words.next() orelse "";
        if (all) {
            var text = Io.Writer.Allocating.init(a);
            try text.writer.writeAll(name);
            while (words.next()) |word| try text.writer.print(" {s}", .{word});
            name = text.written();
        } else {
            if (std.mem.findScalarLast(u8, name, '/')) |i| name = name[i + 1 ..];
            if (std.mem.endsWith(u8, name, ":")) name = name[0 .. name.len - 1];
            if (std.mem.startsWith(u8, name, "-")) name = name[1..];
        }
        return .{ .pid = pid, .cols = .{ user, id, start, cpu, mem, state(status, channel), name } };
    }
    fn task(a: Alloc, line: Str) !?Row {
        var fields = std.mem.splitSequence(u8, std.mem.trim(u8, line, "\r\""), "\",\"");
        const name = fields.next() orelse return null;
        const id = fields.next() orelse return null;
        const pid = std.fmt.parseInt(u32, id, 10) catch return null;
        _ = fields.next() orelse return null;
        _ = fields.next() orelse return null;
        const size = fields.next() orelse return null;
        const status = fields.next() orelse return null;
        const user = fields.next() orelse return null;
        const cpu = try duration(a, fields.next() orelse return null);
        const mem = try a.alloc(u8, size.len + 1);
        var n: usize = 0;
        for (size) |c| if (std.ascii.isDigit(c)) {
            mem[n] = c;
            n += 1;
        };
        mem[n] = 'K';
        return .{ .pid = pid, .cols = .{ std.fs.path.basenameWindows(user), id, "?", cpu, mem[0 .. n + 1], status, name } };
    }
    fn print(row: Row, width: [7]usize, out: *Io.Writer) !void {
        for (row.cols, 0..) |field, i| {
            if (i != 0) try out.writeByte(' ');
            if (i > 0 and i < 5) try out.splatByteAll(' ', width[i] - field.len);
            try out.writeAll(field);
            if (i == 0 or i == 5) try out.splatByteAll(' ', width[i] - field.len);
        }
        try out.writeByte('\n');
    }
};
fn table(a: Alloc, raw: Str, win: bool, all: bool, user: ?Str, signal: ?Str, targets: []const Str, out: *Io.Writer) !void {
    var rows: std.ArrayList(Row) = .empty;
    var widths: [7]usize = @splat(0);
    var chosen: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const row = (if (win) try Row.task(a, line) else try Row.parse(a, line, all)) orelse continue;
        for (row.cols, 0..) |field, i| widths[i] = @max(widths[i], field.len);
        if (user) |u| {
            if (!(if (win) std.ascii.eqlIgnoreCase(u, row.cols[0]) else eq(u, row.cols[0]))) continue;
            chosen = @max(chosen, row.cols[1].len);
        }
        try rows.append(a, row);
    }
    if (user) |u| {
        widths[0] = u.len;
        widths[1] = chosen;
    }
    std.mem.sort(Row, rows.items, {}, Row.less);
    if (signal) |sig| {
        for (targets) |name| for (rows.items) |row| {
            if (eq(row.cols[6], name) or eq(row.cols[1], name)) {
                try out.writeAll("/bin/kill");
                if (sig.len != 0) try out.print(" {s}", .{sig});
                try out.print(" {d} # ", .{row.pid});
                try row.print(widths, out);
            }
        };
    } else for (rows.items) |row| try row.print(widths, out);
}
pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, cmd: Command, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = argv;
    const all = (cmd == .ps or cmd == .psu) and args.len > 0 and eq(args[0], "-a");
    if (all) args = args[1..];
    if (cmd == .psu and args.len > 1) {
        std.debug.print("usage: psu [-a] [user]\n", .{});
        return 1;
    }
    const user: ?Str = if (cmd == .ps) null else if (cmd == .psu and args.len > 0) args[0] else env.get("USER") orelse env.get("USERNAME") orelse "";
    const signal: ?Str = switch (cmd) {
        .ps, .psu => null,
        .start => "-CONT",
        .stop => "-STOP",
        .slay => "-9",
        .kill => blk: {
            if (args.len == 0 or !std.mem.startsWith(u8, args[0], "-")) break :blk "";
            const flag = args[0];
            args = args[1..];
            break :blk flag;
        },
        else => unreachable,
    };
    if (signal != null and args.len == 0) return 0;
    const command: []const Str = if (windows) &.{ try std.fs.path.join(a, &.{ env.get("SystemRoot") orelse "C:\\Windows", "System32", "tasklist.exe" }), "/V", "/FO", "CSV", "/NH" } else &.{ "/bin/ps", "-axww", "-o", "user,pid,start,time,rss,stat,wchan,command" };
    const result = try std.process.run(a, io, .{ .argv = command, .environ_map = env, .stdout_limit = .unlimited });
    if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
    if (result.term != .exited or result.term.exited != 0) return 1;
    var names: std.ArrayList(Str) = .empty;
    for (args) |arg| try names.append(a, arg);
    try table(a, result.stdout, windows, all, user, signal, names.items, out);
    return 0;
}

test "process tables sort, filter, and print signal commands without executing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sample = "USER PID START TIME RSS STAT WCHAN COMMAND\nother 999 04:12:59 00:01:05 435 R - /bin/test\nme 13 Jan 9 0:04.18 12 S+ pause -rc\nme 3 09:11:22 01:04:09 8 R - /bin/cat:   file\n";
    var b = Io.Writer.Allocating.init(a);
    try table(a, sample, false, false, "me", "-STOP", &.{ "cat", "13" }, &b.writer);
    try std.testing.expectEqualStrings("/bin/kill -STOP 3 # me  3 09:11 64:09   8K Ready cat\n/bin/kill -STOP 13 # me 13 Jan-9  0:04  12K pause rc\n", b.written());
    b.writer.end = 0;
    try table(a, "\"test.exe\",\"32\",\"Console\",\"1\",\"1,234 K\",\"Running\",\"HOST\\Me\",\"0:01:02\",\"sample\"\r\n", true, false, "me", null, &.{}, &b.writer);
    try std.testing.expectEqualStrings("Me 32 ? 1:02 1234K Running test.exe\n", b.written());
}
