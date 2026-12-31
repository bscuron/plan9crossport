// Mail profile files and the Upas classifier. Keep insertion order for
// keyword ties, and sort lexically only when serializing the hash table.
const std = @import("std");
const Io = std.Io;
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
pub const Profile = struct {
    table: Table = .empty,
    name: Str = "",
    pub fn increment(p: *Profile, a: Alloc, key: Str, delta: i64, date: i64) !void {
        const g = try p.table.getOrPut(a, key);
        if (!g.found_existing) g.value_ptr.* = .{};
        g.value_ptr.count = try std.math.add(i64, g.value_ptr.count, delta);
        g.value_ptr.date = @max(g.value_ptr.date, date);
    }
    pub fn read(p: *Profile, a: Alloc, data: Str, scale: i64, now: i64) !void {
        if (data.len == 0) return;
        var lines = std.mem.splitScalar(u8, data, '\n');
        if (!eq(lines.next().?, "# hash table")) return error.BadHashTable;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const i = std.mem.findScalarLast(u8, line, '\t') orelse return error.BadHashTable;
            var fields = std.mem.tokenizeScalar(u8, line[i + 1 ..], ' ');
            const count = try std.fmt.parseInt(u32, fields.next() orelse return error.BadHashTable, 10);
            const date = if (fields.next()) |s| try std.fmt.parseInt(i64, s, 10) else now;
            if (fields.next() != null) return error.BadHashTable;
            try p.increment(a, line[0..i], try std.math.mul(i64, count, scale), date);
        }
    }
    pub fn load(p: *Profile, io: Io, a: Alloc, path: Str, scale: i64, now: i64) !void {
        p.name = path;
        try p.read(a, try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited), scale, now);
    }
    pub fn write(p: *const Profile, a: Alloc, now: i64, out: *Io.Writer) !void {
        const keys = try a.dupe(Str, p.table.keys());
        defer a.free(keys);
        std.mem.sort(Str, keys, {}, before);
        try out.writeAll("# hash table\n");
        for (keys) |key| {
            const e = p.table.get(key).?;
            if (e.count > 0 and e.date >= now - 30 * 86400) try out.print("{s}\t{d} {d}\n", .{ key, e.count, e.date });
        }
    }
    pub fn save(p: *const Profile, io: Io, a: Alloc, path: Str, now: i64) !void {
        var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer dest.deinit(io);
        var buf: [8192]u8 = undefined;
        var f = dest.file.writerStreaming(io, &buf);
        try p.write(a, now, &f.interface);
        try f.interface.flush();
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
pub fn addhash(io: Io, gpa: Alloc, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var path: ?Str = null;
    var args = argv;
    if (args.len >= 2 and eq(args[0], "-o")) {
        path = args[1];
        args = args[2..];
    }
    if (args.len == 0 or args.len % 2 != 0) return error.Usage;
    const now = Io.Timestamp.now(io, .real).toSeconds();
    var p = Profile{};
    while (args.len != 0) : (args = args[2..]) {
        const scale = try std.fmt.parseInt(i32, args[1], 10);
        if (scale == 0) return error.ZeroScale;
        try p.load(io, a, args[0], scale, now);
    }
    if (path) |file| try p.save(io, a, file, now) else try p.write(a, now, out);
    return 0;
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
        for (flags[1..]) |flag| switch (flag) {
            'k' => keywords = true,
            'D' => debug = true,
            'm' => {
                if (args.len == 0) return error.Usage;
                max = try std.fmt.parseInt(usize, args[0], 10);
                args = args[1..];
            },
            else => return error.Usage,
        };
    }
    const now = Io.Timestamp.now(io, .real).toSeconds();
    var boxes: std.ArrayList(Profile) = .empty;
    while (args.len != 0 and !eq(args[0], "~")) : (args = args[1..]) {
        var p = Profile{};
        try p.load(io, a, args[0], 1, now);
        try boxes.append(a, p);
    }
    if (args.len < 2 or boxes.items.len == 0) return error.Usage;
    for (args[1..]) |file| {
        var message_arena = std.heap.ArenaAllocator.init(gpa);
        defer message_arena.deinit();
        var msg = Profile{};
        try msg.load(io, message_arena.allocator(), file, 1, now);
        var score = Score{};
        try score.classify(boxes.items, &msg, max);
        if (args.len > 2) try out.print("{s}: ", .{file});
        try score.print(boxes.items, keywords, debug, out);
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
