// Mail profile files and the Upas classifier. Keep insertion order for
// keyword ties, and sort lexically only when serializing the hash table.
const std = @import("std");
const Io = std.Io;
const strtol = @import("strtol.zig");
const metadata = @import("metadata.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Entry = struct { count: i64 = 0, date: i64 = 0 };
const Table = std.StringArrayHashMapUnmanaged(Entry);
fn before(_: void, l: Str, r: Str) bool {
    return std.mem.lessThan(u8, l, r);
}
const windows = @import("builtin").os.tag == .windows;

// Bopenlock and addhash retry only lock conflicts. Unix lib9 does not set
// OLOCK for these files. Windows also enforces sharing and byte-range
// locks, so request nonblocking access there and retry at one-second intervals.
fn openProfile(io: Io, path: Str, mode: Io.Dir.OpenFileOptions.Mode) !Io.File {
    const options: Io.Dir.OpenFileOptions = .{
        .mode = mode,
        .lock = if (!windows) .none else if (mode == .read_only) .shared else .exclusive,
        .lock_nonblocking = windows,
    };
    var attempts: usize = 0;
    while (true) {
        attempts += 1;
        return Io.Dir.cwd().openFile(io, path, options) catch |err| {
            if (err != error.WouldBlock and err != error.FileBusy) return err;
            try Io.sleep(io, .fromSeconds(1), .awake);
            if (attempts == 120) return err;
            continue;
        };
    }
}

fn profileError(err: anyerror) Str {
    return switch (err) {
        error.FileBusy, error.WouldBlock => "file is locked",
        else => metadata.errorText(err),
    };
}

fn profileBytes(io: Io, a: Alloc, file: Io.File) !Str {
    var buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(a, .unlimited);
}

pub const Profile = struct {
    table: Table = .empty,
    name: Str = "",
    pub fn increment(p: *Profile, a: Alloc, key: Str, delta: i64, date: i64) !void {
        const g = try p.table.getOrPut(a, key);
        if (!g.found_existing) g.value_ptr.* = .{};
        // hash.h stores the accumulated count in a signed int.
        g.value_ptr.count = @as(i32, @truncate(g.value_ptr.count +% delta));
        g.value_ptr.date = @max(g.value_ptr.date, date);
    }
    pub fn read(p: *Profile, a: Alloc, data: Str, scale: i64, now: i64) !void {
        if (data.len == 0) return;
        const header = std.mem.sliceTo(data, '\n');
        if (!eq(std.mem.sliceTo(header, 0), "# hash table")) return error.BadHashTable;
        if (header.len == data.len) return;
        var rest = data[header.len + 1 ..];
        // Breadhash reads records with Brdline: only complete lines that
        // fit the Bio buffer (including their newline) reach the parser.
        while (std.mem.cutScalar(u8, rest, '\n')) |row| {
            if (row[0].len >= @import("bio.zig").buffer_size) break;
            rest = row[1];
            const line = std.mem.sliceTo(row[0], 0);
            const i = std.mem.findScalarLast(u8, line, '\t') orelse return error.BadHashTable;
            const fields = line[i + 1 ..];
            if (fields.len == 0 or !std.ascii.isDigit(fields[0])) return error.BadHashTable;
            const count = strtol.signedDecimal(fields);
            var date: i32 = @truncate(now);
            if (count.rest.len != 0) {
                if (count.rest[0] != ' ') return error.BadHashTable;
                const stamp = strtol.signedDecimal(count.rest[1..]);
                if (stamp.rest.len != 0) return error.BadHashTable;
                date = @bitCast(@as(u32, @truncate(stamp.value)));
            }
            const n: i32 = @bitCast(@as(u32, @truncate(count.value)));
            try p.increment(a, line[0..i], n *% @as(i32, @truncate(scale)), date);
        }
    }
    pub fn load(p: *Profile, io: Io, a: Alloc, path: Str, scale: i64, now: i64) !void {
        p.name = path;
        const file = try openProfile(io, path, .read_only);
        defer file.close(io);
        try p.read(a, try profileBytes(io, a, file), scale, now);
    }
    pub fn write(p: *const Profile, a: Alloc, now: i64, out: *Io.Writer) !void {
        const keys = try a.dupe(Str, p.table.keys());
        defer a.free(keys);
        std.mem.sort(Str, keys, {}, before);
        try out.writeAll("# hash table\n");
        for (keys) |key| {
            const e = p.table.get(key).?;
            if (e.count > 0 and @as(i32, @truncate(e.date)) +% (30 * 86400) >= now) try out.print("{s}\t{d} {d}\n", .{ key, e.count, e.date });
        }
    }
    pub fn save(p: *const Profile, io: Io, a: Alloc, path: Str, now: i64) !void {
        var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer dest.deinit(io);
        var buf: [8192]u8 = undefined;
        var f = dest.file.writerStreaming(io, &buf);
        try p.write(a, now, &f.interface);
        try f.interface.flush();
        if (windows) {
            // An atomic rename can bypass a lock on the old file. Check
            // write access without truncation, then close before renaming.
            const existing = openProfile(io, path, .write_only) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (existing) |file| file.close(io);
        }
        try dest.replace(io);
    }
    fn frequency(p: *const Profile, key: Str) f64 {
        return @floatFromInt(if (p.table.get(key)) |v| v.count else 0);
    }
};
const Word = struct { key: Str, best: usize = 0, prob: [256]f64 = undefined };
pub const Score = struct {
    words: [32]Word = undefined,
    len: usize = 0,
    best: usize = 0,
    prob: f64 = 0,
    fn consider(s: *Score, w: Word, max: usize) void {
        var i: usize = 0;
        while (i < s.len and s.words[i].prob[s.words[i].best] > w.prob[w.best]) i += 1;
        if (i == max) return;
        s.len = @min(max, s.len + 1);
        std.mem.copyBackwards(Word, s.words[i + 1 .. s.len], s.words[i .. s.len - 1]);
        s.words[i] = w;
    }
    pub fn classify(s: *Score, boxes: []const Profile, msg: *const Profile, max: usize) !void {
        if (boxes.len == 0 or boxes.len > 256 or max > 32) return error.InvalidProfileCount;
        const keys = msg.table.keys();
        var n = keys.len;
        while (n > 0) {
            n -= 1;
            var word = Word{ .key = keys[n] };
            var total: f64 = 0;
            var sum: f64 = 0;
            for (boxes, 0..) |*box, i| {
                const count = box.frequency(word.key);
                total += count;
                word.prob[i] = @min(1.0, count / @max(1.0, box.frequency("*nmsg*")));
                sum += word.prob[i];
            }
            for (0..boxes.len) |i| {
                word.prob[i] = if (total < 5) if (i == 0) 0.5 else 0.1 else std.math.clamp(word.prob[i] / sum, 0.01, 0.99);
                if (word.prob[i] > word.prob[word.best]) word.best = i;
            }
            s.consider(word, max);
        }
        var total: f64 = 0;
        for (0..boxes.len) |i| {
            var p: f64 = 1;
            for (s.words[0..s.len]) |w| p *= w.prob[i];
            if (p > s.prob) {
                s.prob = p;
                s.best = i;
            }
            total += p;
        }
        s.prob /= total;
    }
    pub fn print(s: *const Score, boxes: []const Profile, keywords: bool, debug: bool, out: *Io.Writer) !void {
        try out.print("{s} {d:.6}", .{ boxes[s.best].name, s.prob });
        if (keywords) for (s.words[0..s.len]) |w| try out.print(" {s} {d:.6}", .{ w.key, w.prob[s.best] });
        try out.writeByte('\n');
        if (debug) for (s.words[0..s.len]) |w| {
            try out.print("{s} {d:.6}", .{ w.key, w.prob[s.best] });
            if (w.prob[s.best] < w.prob[w.best]) try out.print(" ({d:.6} {s})", .{ w.prob[w.best], boxes[w.best].name });
            try out.writeByte('\n');
        };
    }
};
fn addhashUsage() u8 {
    std.debug.print("addhash [-o out] file scale [file scale]...\n", .{});
    return 1;
}

pub fn addhash(io: Io, gpa: Alloc, name: Str, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var path: ?Str = null;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (eq(flag, "--")) break;
        if (flag[1] != 'o') return addhashUsage();
        if (flag.len > 2) {
            path = flag[2..];
        } else {
            if (args.len == 0) return addhashUsage();
            path = args[0];
            args = args[1..];
        }
    }
    if (args.len == 0 or args.len % 2 != 0) return addhashUsage();
    const now = Io.Timestamp.now(io, .real).toSeconds();
    var p = Profile{};
    while (args.len != 0) : (args = args[2..]) {
        const file = openProfile(io, args[0], .read_only) catch |err| {
            std.debug.print("{s}: open {s}: {s}\n", .{ name, args[0], profileError(metadata.pathError(io, args[0], err)) });
            return 1;
        };
        defer file.close(io);
        const scale = strtol.atoi(args[1]);
        if (scale == 0) {
            std.debug.print("{s}: 0 scale given\n", .{name});
            return 1;
        }
        const data = try profileBytes(io, a, file);
        p.read(a, data, scale, now) catch |err| {
            if (err != error.BadHashTable) return err;
            std.debug.print("{s}: bad hash table format\n", .{name});
            return 1;
        };
    }
    if (path) |file| {
        p.save(io, a, file, now) catch |err| {
            std.debug.print("{s}: could not open {s}: {s}\n\n", .{ name, file, profileError(metadata.pathError(io, file, err)) });
            return 1;
        };
    } else try p.write(a, now, out);
    return 0;
}
fn usage() u8 {
    std.debug.print("usage: bayes [-D] [-m maxword] boxhash ... ~ msghash ...\n", .{});
    return 1;
}

fn loadProfile(io: Io, a: Alloc, file: Str, now: i64) !?Profile {
    var p = Profile{};
    p.load(io, a, file, 1, now) catch |err| {
        switch (err) {
            error.OutOfMemory => return err,
            error.BadHashTable => std.debug.print("bayes: bad hash table format\n", .{}),
            else => std.debug.print("bayes: open {s}: {s}\n", .{ file, profileError(err) }),
        }
        return null;
    };
    return p;
}

pub fn bayes(io: Io, gpa: Alloc, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = argv;
    var debug = false;
    var keywords = false;
    var max: usize = 15;
    while (args.len > 0 and args[0].len >= 2 and args[0][0] == '-') {
        const flags = args[0];
        args = args[1..];
        if (eq(flags, "--")) break;
        for (flags[1..], 2..) |flag, i| switch (flag) {
            'k' => keywords = true,
            'D' => debug = true,
            'm' => {
                const value = if (i < flags.len) flags[i..] else blk: {
                    if (args.len == 0) return usage();
                    const value = args[0];
                    args = args[1..];
                    break :blk value;
                };
                max = @intCast(@max(0, strtol.atoi(value)));
                if (max > 32) {
                    std.debug.print("bayes: cannot keep more than 32 words\n", .{});
                    return 1;
                }
                break;
            },
            else => return usage(),
        };
    }
    var n: usize = 0;
    while (n < args.len and !eq(args[n], "~")) n += 1;
    if (n > 256) {
        std.debug.print("bayes: cannot handle more than 256 tables\n", .{});
        return 1;
    }
    if (n == 0 or n + 1 >= args.len) return usage();
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const boxes = try a.alloc(Profile, n);
    for (args[0..n], boxes) |path, *box| box.* = try loadProfile(io, a, path, now) orelse return 1;
    const messages = args[n + 1 ..];
    for (messages) |file| {
        var message_arena = std.heap.ArenaAllocator.init(gpa);
        defer message_arena.deinit();
        const msg = try loadProfile(io, message_arena.allocator(), file, now) orelse return 1;
        var score = Score{};
        try score.classify(boxes, &msg, max);
        if (messages.len > 1) try out.print("{s}: ", .{file});
        try score.print(boxes, keywords, debug, out);
    }
    return 0;
}
test "weighted profile subtraction drops stale words and reproduces Upas scores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "# hash table\n*nmsg*\t10 2000000000\nwork\t9 2000000000\nbuy\t1 2000000000\n";
    const spam = "# hash table\n*nmsg*\t10 2000000000\nwork\t1 2000000000\nbuy\t8 2000000000\n";
    var boxes = [_]Profile{ .{ .name = "compare-good" }, .{ .name = "compare-spam" } };
    try boxes[0].read(a, good, 1, 2000000000);
    try boxes[1].read(a, spam, 1, 2000000000);
    var msg = Profile{};
    try msg.read(a, "# hash table\nbuy\t1\nunknown\t1\n", 1, 2000000000);
    var score = Score{};
    try score.classify(&boxes, &msg, 15);
    var w = Io.Writer.Allocating.init(a);
    try score.print(&boxes, true, true, &w.writer);
    try std.testing.expectEqualStrings("compare-spam 0.615385 buy 0.888889 unknown 0.100000\nbuy 0.888889\nunknown 0.100000 (0.500000 compare-good)\n", w.written());
    try boxes[0].read(a, spam, -1, 2000000000);
    try boxes[0].increment(a, "old", 4, 100);
    w.clearRetainingCapacity();
    try boxes[0].write(a, 2000000000, &w.writer);
    try std.testing.expectEqualStrings("# hash table\nwork\t8 2000000000\n", w.written());
}
test "Breadhash parses complete records through the last tab and stops at partial lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = Profile{};
    try p.read(a, "# hash table\na\tb\t010  +12\nignored\t1", 1, 42);
    try std.testing.expectEqual(1, p.table.count());
    try std.testing.expectEqual(Entry{ .count = 10, .date = 12 }, p.table.get("a\tb").?);
    for ([_]Str{ "", "a\t+1", "a\t 1", "a\t1_0", "a\t1 2 " }) |record| {
        const file = try std.mem.concat(a, u8, &.{ "# hash table\n", record, "\n" });
        try std.testing.expectError(error.BadHashTable, p.read(a, file, 1, 42));
    }
}

test "upas hash input requires complete Bio rows and C decimal fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = 2000000000;
    const header = "# hash table\n";
    var p = Profile{};
    for ([_]Str{ "\n", "x\t 1\n", "x\t+1\n", "x\t1_0\n", "x\t1  \n", "x\t1 2000000000 \n" }) |bad| {
        try t.expectError(error.BadHashTable, p.read(a, try std.mem.concat(a, u8, &.{ header, bad }), 1, now));
    }
    try p.read(a, header ++ "a\t4294967300  +2000000000\nb\t1 \nc\t2147483647\nd\t1 2147483647\nlast\t1", 2, now);
    const long: [8192]u8 = @splat('x');
    try p.read(a, header ++ "a\t1 1999999999\n" ++ long ++ "\nlost\t1\n", 1, now);
    var w = Io.Writer.Allocating.init(a);
    try p.write(a, now, &w.writer);
    try t.expectEqualStrings(header ++ "a\t9 2000000000\n", w.written());
}

test "upas addhash accepts attached output, scale prefixes and in-place subtraction" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.joinZ(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "table" });
    defer t.allocator.free(path);
    const flag = try std.fmt.allocPrintSentinel(t.allocator, "-o{s}", .{path}, 0);
    defer t.allocator.free(flag);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "table", .data = "# hash table\nx\t3 2000000000\n" });
    var w = Io.Writer.Allocating.init(t.allocator);
    defer w.deinit();
    try t.expectEqual(0, try addhash(t.io, t.allocator, "addhash", &.{ flag, "--", path, "010", path, "-1x" }, &w.writer));
    try t.expectEqual(0, w.written().len);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("# hash table\nx\t21 2000000000\n", try tmp.dir.readFile(t.io, "table", &buf));
}

test "upas profile retries lock conflicts but stops on permanent errors" {
    const t = std.testing;
    const Fixture = struct {
        attempts: usize = 0,
        sleeps: usize = 0,
        busy: usize,
        failure: Io.File.OpenError,

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: Str, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.attempts += 1;
            if (self.attempts <= self.busy) return self.failure;
            return dir.openFile(t.io, path, options);
        }

        fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            std.debug.assert(timeout.duration.raw.toSeconds() == 1);
            self.sleeps += 1;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "profile" });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "profile", .data = "original" });
    var vtable = Io.failing.vtable.*;
    vtable.dirOpenFile = Fixture.open;
    vtable.sleep = Fixture.sleep;
    var fixture = Fixture{ .busy = 2, .failure = error.WouldBlock };
    const io = Io{ .userdata = &fixture, .vtable = &vtable };
    const reader = try openProfile(io, path, .read_only);
    reader.close(t.io);
    try t.expectEqual(3, fixture.attempts);
    try t.expectEqual(2, fixture.sleeps);
    fixture = .{ .busy = 120, .failure = error.FileBusy };
    try t.expectError(error.FileBusy, openProfile(io, path, .write_only));
    try t.expectEqual(120, fixture.attempts);
    try t.expectEqual(120, fixture.sleeps);
    fixture = .{ .busy = 1, .failure = error.AccessDenied };
    try t.expectError(error.AccessDenied, openProfile(io, path, .write_only));
    try t.expectEqual(0, fixture.sleeps);
    fixture = .{ .busy = 1, .failure = error.FileBusy };
    const writer = try openProfile(io, path, .write_only);
    writer.close(t.io);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("original", try tmp.dir.readFile(t.io, "profile", &buf));
}
