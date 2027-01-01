const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const fmtString = @import("utf.zig").fmtString;
const fileio = @import("fileio.zig");

// diff/main.c disables passwd and group lookups for every stat and
// directory scan. Use the Plan 9 qid type, including symlink semantics.
const stat_options = fileio.StatOptions{ .numeric_ids = true };
const Operand = struct { directory: bool, inode: u64 };

fn operand(io: Io, alloc: Allocator, path: Str) !Operand {
    var stat = try fileio.dirstatWithOptions(io, alloc, .cwd(), path, stat_options);
    defer stat.deinit();
    return .{ .directory = stat.entry.qid.kind & 0x80 != 0, .inode = stat.entry.qid.path };
}

const Line = struct {
    text: Str,
    key: Str,
    value: i32,
    fetch: Str,

    fn matches(x: Line, y: Line) bool {
        // check() compares the returned lengths and then uses strcmp.
        return x.key.len == y.key.len and std.mem.eql(u8, std.mem.sliceTo(x.key, 0), std.mem.sliceTo(y.key, 0));
    }
};

fn readLine(rest: *Str) Str {
    const n = std.mem.findScalar(u8, rest.*, '\n') orelse rest.len;
    const raw = rest.*[0..@min(4095, n)];
    rest.* = rest.*[@min(rest.len, n + 1)..];
    return raw;
}

// diffio.c uses this folded sum to group lines before matching them.
// Under -b each coalesced space advances the shift without adding a byte.
fn lineValue(key: Str, whitespace: u8) i32 {
    var sum: i64 = 1;
    var shift: u4 = 0;
    for (key) |c| {
        if (whitespace != 'b' or c != ' ') sum += @as(i64, @as(i8, @bitCast(c))) << shift;
        shift +%= 7;
    }
    sum = (sum & 0xffff) + (sum >> 16);
    const low: i16 = @truncate(sum);
    const high: i16 = @truncate(sum >> 16);
    return @as(i32, low) + high;
}

fn lines(a: Allocator, text: Str, whitespace: u8) ![]Line {
    var result: std.ArrayList(Line) = .empty;
    var rest = text;
    var fetch_at: usize = 0;
    while (rest.len != 0) {
        const raw = readLine(&rest);
        var key = raw;
        if (whitespace != 0) {
            const buf = try a.alloc(u8, raw.len);
            var used: usize = 0;
            var space = false;
            for (raw) |c| {
                if (std.ascii.isWhitespace(c)) {
                    space = true;
                    continue;
                }
                if (space and whitespace == 'b') {
                    buf[used] = ' ';
                    used += 1;
                }
                space = false;
                buf[used] = c;
                used += 1;
            }
            key = buf[0..used];
        }
        const value = lineValue(key, whitespace);
        if (value == 0) break; // prepare() also treats a zero line value as EOF.
        // squishspace() verifies C strings, unlike readhash() which
        // also processes bytes following an embedded NUL.
        if (whitespace != 0) key = std.mem.trimEnd(u8, std.mem.sliceTo(key, 0), " ");
        // check() adds the clipped length plus a newline to its seek
        // table, even when readLine consumed many more bytes.
        try result.append(a, .{ .text = raw, .key = key, .value = value, .fetch = text[fetch_at..] });
        fetch_at += raw.len + 1;
    }
    return result.items;
}

const Range = struct {
    start: usize,
    end: usize,

    fn label(r: Range, w: *Io.Writer, delim: u8) !void {
        if (r.start == r.end) return w.print("{d}", .{r.start});
        try w.print("{d}", .{r.start + 1});
        if (r.end > r.start + 1) try w.print("{c}{d}", .{ delim, r.end });
    }

    fn print(r: Range, w: *Io.Writer, source: []const Line, prefix: Str) !void {
        if (r.start == r.end) return;
        // fetch() seeks once per range, then reads physical lines.
        var rest = source[r.start].fetch;
        for (r.start..r.end) |_| {
            try w.writeAll(prefix);
            try @import("utf.zig").writeFmtString(w, readLine(&rest));
            try w.writeByte('\n');
        }
    }
};
const Change = struct { old: Range, new: Range };
const Candidate = struct { x: usize, y: usize, previous: ?usize };

// Hunt-Szymanski matching in increasing second-file order, as in
// diffreg.c. Only keep a candidate when it improves an existing chain.
fn changes(a: Allocator, x: []const Line, y: []const Line) ![]Change {
    var prefix: usize = 0;
    var xe = x.len;
    var ye = y.len;
    while (prefix < @min(xe, ye) and x[prefix].value == y[prefix].value) prefix += 1;
    while (prefix < @min(xe, ye) and x[xe - 1].value == y[ye - 1].value) {
        xe -= 1;
        ye -= 1;
    }
    var index: std.AutoHashMapUnmanaged(i32, std.ArrayList(usize)) = .empty;
    for (y[prefix..ye], prefix..) |line, j| {
        const slot = try index.getOrPut(a, line.value);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, j);
    }
    var chain: std.ArrayList(Candidate) = .empty;
    var ends: std.ArrayList(usize) = .empty;
    for (x[prefix..xe], prefix..) |line, i| {
        const found = index.get(line.value) orelse continue;
        var displaced: ?usize = null;
        var level: usize = 0;
        for (found.items) |j| {
            if (displaced) |old| if (j <= chain.items[old].y) continue;
            var lo: usize = 0;
            var hi = ends.items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (chain.items[ends.items[mid]].y < j) lo = mid + 1 else hi = mid;
            }
            if (lo < ends.items.len and chain.items[ends.items[lo]].y == j) continue;
            const pos = chain.items.len;
            // Never link two matches from this same first-file line.
            const previous = if (lo == level) displaced else ends.items[lo - 1];
            try chain.append(a, .{ .x = i, .y = j, .previous = previous });
            if (lo == ends.items.len) {
                try ends.append(a, pos);
                break;
            }
            displaced = ends.items[lo];
            level = lo + 1;
            ends.items[lo] = pos;
        }
    }
    // As in unravel() and check(), verify the chosen sequence only
    // after matching. A rejected pair does not trigger another search.
    // The original verification loop stops before the last old line.
    const matches = try a.alloc(usize, x.len);
    @memset(matches, y.len);
    for (0..prefix) |i| matches[i] = i;
    for (xe..x.len, ye..) |i, j| matches[i] = j;
    var last = ends.pop();
    while (last) |k| {
        const candidate = chain.items[k];
        matches[candidate.x] = candidate.y;
        last = candidate.previous;
    }
    var list: std.ArrayList(Change) = .empty;
    var xs: usize = 0;
    var ys: usize = 0;
    for (matches, 0..) |j, i| {
        if (j == y.len or (i + 1 < x.len and !x[i].matches(y[j]))) continue;
        if (xs != i or ys != j) try list.append(a, .{
            .old = .{ .start = xs, .end = i },
            .new = .{ .start = ys, .end = j },
        });
        xs = i + 1;
        ys = j + 1;
    }
    if (xs != x.len or ys != y.len) try list.append(a, .{
        .old = .{ .start = xs, .end = x.len },
        .new = .{ .start = ys, .end = y.len },
    });
    return list.items;
}

const Pair = struct {
    old: []const Line,
    new: []const Line,
    x: Str,
    y: Str,
    out: *Io.Writer,

    fn display(p: Pair, c: Change, mode: u8) !void {
        const w = p.out;
        const verb: u8 = if (c.old.start == c.old.end) 'a' else if (c.new.start == c.new.end) 'd' else 'c';
        if (mode == 'n') try w.print("{f}:", .{fmtString(p.x)});
        if (mode == 'f') try w.writeByte(verb);
        try c.old.label(w, if (mode == 'f') ' ' else ',');
        if (mode == 'n') try w.print(" {c} {f}:", .{ verb, fmtString(p.y) }) else if (mode != 'f') try w.writeByte(verb);
        const normal = mode == 0 or mode == 'n';
        if (normal) try c.new.label(w, ',');
        try w.writeByte('\n');
        if (normal) {
            try c.old.print(w, p.old, "< ");
            if (verb == 'c') try w.writeAll("---\n");
        }
        try c.new.print(w, p.new, if (normal) "> " else "");
        if (!normal and verb != 'd') try w.writeAll(".\n");
    }

    fn context(p: Pair, edits: []const Change, all: bool) !void {
        const w = p.out;
        var i: usize = 0;
        while (i < edits.len) {
            var j = i + 1;
            while (j < edits.len and (all or edits[j].old.start < edits[j - 1].old.end + 6)) j += 1;
            const old = Range{ .start = if (all) 0 else edits[i].old.start -| 3, .end = if (all) p.old.len else @min(p.old.len, edits[j - 1].old.end + 3) };
            const new = Range{ .start = if (all) 0 else edits[i].new.start -| 3, .end = if (all) p.new.len else @min(p.new.len, edits[j - 1].new.end + 3) };
            try w.print("{f}:", .{fmtString(p.x)});
            try old.label(w, ',');
            try w.print(" - {f}:", .{fmtString(p.y)});
            try new.label(w, ',');
            try w.writeByte('\n');
            var at = old.start;
            for (edits[i..j]) |change| {
                try (Range{ .start = at, .end = change.old.start }).print(w, p.old, "  ");
                try change.old.print(w, p.old, "- ");
                try change.new.print(w, p.new, "+ ");
                at = change.old.end;
            }
            try (Range{ .start = at, .end = old.end }).print(w, p.old, "  ");
            i = j;
        }
    }
};

fn binary(bytes: Str) bool {
    var sample = bytes[0..@min(1024, bytes.len)];
    while (sample.len > 4) {
        const c = @import("utf.zig").decode(sample).?;
        if (c.value == 0 or (c.value > 127 and c.value <= 160)) return true;
        sample = sample[c.width..];
    }
    return false;
}

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

const Diff = struct {
    io: Io,
    alloc: Allocator,
    direct: *Io.Writer,
    out: Io.Writer,
    mode: u8 = 0,
    blank: u8 = 0,
    multiple: bool = false,
    recurse: bool = false,
    changed: bool = false,
    seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty,

    // Text uses Bprint while binary notices go directly to stdout.
    // Preserve the Bio buffer independently of the caller's writer.
    fn drain(out: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const d: *Diff = @fieldParentPtr("out", out);
        const n = @import("format.zig").fillRunes(out, data, splat);
        try d.direct.writeAll(out.buffered());
        try d.direct.flush();
        out.end = 0;
        return n;
    }

    fn problem(d: *Diff, operation: Str, path: Str, err: anyerror) !void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try d.out.flush();
        std.debug.print("diff: cannot {s} {f}: {s}\n", .{ operation, fmtString(path), @import("metadata.zig").errorText(err) });
        if (!d.multiple) return error.ComparisonFailed;
    }

    const Input = struct { text: Str, is_binary: bool, directory: bool = false };

    fn readInput(d: *Diff, a: Allocator, path: Str, stdin: bool, probe: bool) !Input {
        const file = if (stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(d.io, path, .{});
        defer if (!stdin) file.close(d.io);
        const kind = if (stdin) .file else (try file.stat(d.io)).kind;
        if (kind == .directory) return .{ .text = "", .is_binary = false, .directory = true };
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(d.io, &buf);
        const data = try reader.interface.allocRemaining(a, .unlimited);
        const is_binary = probe and binary(data);
        // prepare() reads a 1024-byte sample, then tries to rewind. A
        // short pipe reaches EOF during that read and cannot rewind. For
        // longer pipes preserve the snapshot instead of fetching bytes
        // from a failed seek. An explicit "-" is already a snapshot.
        const pipe = probe and data.len < 1024 and kind == .named_pipe;
        return .{ .text = if (pipe) "" else data, .is_binary = is_binary };
    }

    fn files(d: *Diff, a: Allocator, x: Str, y: Str, stdin: bool) !void {
        // Multi-file statfile() snapshots "-" in a temporary file.
        // Keep it in this comparison's arena under its original label.
        const first = d.readInput(a, x, stdin, true) catch |err| return d.problem(if (stdin) "read" else "open", x, err);
        const second = d.readInput(a, y, false, !first.is_binary) catch |err| return d.problem("open", y, err);
        const left = first.text;
        const right = second.text;
        // If a constructed file path names another directory, Bio treats
        // its read as EOF and reports an inactive stream on the text rewind.
        const is_binary = first.is_binary or second.is_binary;
        if (!is_binary) {
            if (first.directory) std.debug.print("Bseek: unknown state 0\n", .{});
            if (second.directory) std.debug.print("Bseek: unknown state 0\n", .{});
        }
        if (std.mem.eql(u8, left, right)) return;
        if (is_binary) {
            // Upstream's binary comparison reports differences without changing status.
            try d.direct.print("binary files {f} {f} differ\n", .{ fmtString(x), fmtString(y) });
            try d.direct.flush();
            return;
        }
        const p = Pair{ .old = try lines(a, left, d.blank), .new = try lines(a, right, d.blank), .x = x, .y = y, .out = &d.out };
        const edits = try changes(a, p.old, p.new);
        if (edits.len == 0) return;
        d.changed = true;
        if (d.multiple) {
            try d.out.writeAll("diff ");
            if (d.mode != 0) try d.out.print("-{c} ", .{d.mode});
            try d.out.print("{f} {f}\n", .{ fmtString(x), fmtString(y) });
        }
        if (d.mode == 'c' or d.mode == 'a') return p.context(edits, d.mode == 'a');
        if (d.mode == 'e') std.mem.reverse(Change, edits);
        for (edits) |change| try p.display(change, d.mode);
    }

    fn openDirectory(io: Io, path: Str) !fileio.DirectoryReader {
        const file = try fileio.p9open(io, .cwd(), path, fileio.OREAD);
        errdefer file.close(io);
        var reader = try fileio.DirectoryReader.init(io, file);
        reader.options = stat_options;
        return reader;
    }

    fn names(d: *Diff, a: Allocator, path: Str) !?[]Str {
        var reader = openDirectory(d.io, path) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try d.out.flush();
            std.debug.print("diff: can't open {f}\n", .{fmtString(path)});
            return null;
        };
        defer reader.close(d.io);
        var entries = try reader.dirreadall(d.io, d.alloc);
        defer entries.deinit();
        const list = try a.alloc(Str, entries.entries.len);
        for (list, entries.entries) |*name, entry| name.* = try a.dupe(u8, entry.name);
        std.mem.sort(Str, list, {}, less);
        return list;
    }

    fn pathname(d: *Diff, a: Allocator, path: Str, name: Str) !?Str {
        // mkpathname always appends a separator, including when the
        // operand already ends with one. This spelling appears in output.
        if (path.len + name.len > 1024) {
            try d.out.flush();
            std.debug.print("diff: pathname {f}/{f} too long\n", .{ fmtString(path), fmtString(name) });
            return null;
        }
        // mkpathname uses sprint("%s/%s") before opening the child.
        // Keep raw bytes for sorting and direct command-line operands.
        const full = try std.fmt.allocPrint(a, "{f}{c}{f}", .{ fmtString(path), std.fs.path.sep, fmtString(name) });
        // Never let a truncated child name redirect recursion to its
        // own directory or the parent. Retain that entry's raw spelling.
        const child = full[std.mem.findScalarLast(u8, full, std.fs.path.sep).? + 1 ..];
        if (child.len == 0 or std.mem.eql(u8, child, ".") or std.mem.eql(u8, child, ".."))
            return try std.fmt.allocPrint(a, "{s}{c}{s}", .{ path, std.fs.path.sep, name });
        return full;
    }

    fn compare(d: *Diff, x: Str, y: Str, nested: bool) anyerror!void {
        var arena = std.heap.ArenaAllocator.init(d.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const xs = operand(d.io, d.alloc, x) catch |err| {
            // Two-operand comparisons already passed main's stat checks.
            // Only a missing top-level "-" in a longer list means stdin.
            if (!nested and err == error.FileNotFound and std.mem.eql(u8, x, "-")) {
                return d.files(a, x, try d.pathname(a, y, x) orelse return, true);
            }
            return d.problem("stat", x, err);
        };
        const ys = operand(d.io, d.alloc, y) catch |err| return d.problem("stat", y, err);
        if (!xs.directory or !ys.directory) {
            const left = if (xs.directory) try d.pathname(a, x, std.fs.path.basename(y)) orelse return else x;
            const right = if (ys.directory) try d.pathname(a, y, std.fs.path.basename(x)) orelse return else y;
            return d.files(a, left, right, false);
        }
        d.multiple = true;
        if (nested and !d.recurse) return d.out.print("Common subdirectories: {f} and {f}\n", .{ fmtString(x), fmtString(y) });
        const pair = [2]u64{ xs.inode, ys.inode };
        if ((try d.seen.getOrPut(d.alloc, pair)).found_existing) return;
        defer _ = d.seen.remove(pair);
        // scandir tries both operands before abandoning an unreadable pair.
        const left_names = try d.names(a, x);
        const right_names = try d.names(a, y);
        var l = left_names orelse return;
        var r = right_names orelse return;
        while (l.len != 0 or r.len != 0) {
            const cmp = if (l.len == 0) std.math.Order.gt else if (r.len == 0) std.math.Order.lt else std.mem.order(u8, l[0], r[0]);
            if (cmp == .eq) {
                if (try d.pathname(a, x, l[0])) |left| {
                    if (try d.pathname(a, y, r[0])) |right| try d.compare(left, right, true);
                }
            } else if (d.mode == 0 or d.mode == 'n') {
                try d.out.print("Only in {f}: {f}\n", .{ fmtString(if (cmp == .lt) x else y), fmtString(if (cmp == .lt) l[0] else r[0]) });
            }
            if (cmp != .gt) l = l[1..];
            if (cmp != .lt) r = r[1..];
        }
    }
};

const diff_usage = "diff [ -acefmnbwr ] file1 ... file2\n";

fn diffUsage() u8 {
    std.debug.print("diff: " ++ diff_usage, .{});
    return 1;
}

fn missing(path: Str) u8 {
    std.debug.print("diff: can't stat {f}\n", .{fmtString(path)});
    return 1;
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var buffer: [@import("bio.zig").buffer_size]u8 = undefined;
    var d = Diff{
        .io = io,
        .alloc = alloc,
        .direct = out,
        .out = .{ .buffer = &buffer, .vtable = &.{ .drain = Diff.drain } },
    };
    defer d.seen.deinit(alloc);
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        for (args[0][1..]) |c| switch (c) {
            'a', 'c', 'e', 'f', 'n' => d.mode = c,
            'b', 'w' => d.blank = c,
            'r' => {
                d.recurse = true;
                d.multiple = true;
            },
            'm' => d.multiple = true,
            else => {
                std.debug.print("Usage: " ++ diff_usage, .{});
                return 1;
            },
        };
        args = args[1..];
    }
    if (args.len < 2) return diffUsage();
    const target = args[args.len - 1];
    const info = operand(io, alloc, target) catch return missing(target);
    if (args.len > 2) {
        if (!info.directory) return diffUsage();
        d.multiple = true;
    } else {
        _ = operand(io, alloc, args[0]) catch return missing(args[0]);
    }
    for (args[0 .. args.len - 1]) |path| d.compare(path, target, false) catch |err| {
        if (err == error.ComparisonFailed) return 1;
        if (err == error.WriteFailed or err == error.OutOfMemory) return err;
        std.debug.print("diff: {f} {f}: {s}\n", .{ fmtString(path), fmtString(target), @errorName(err) });
        if (!d.multiple) return 1;
    };
    try d.out.flush();
    return @intFromBool(d.changed);
}

test "diff prunes common ends and emits middle insertions and deletions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const p = Pair{ .old = try lines(a, "a\nx\nb\nc\n", 0), .new = try lines(a, "a\nb\ny\nc\n", 0), .x = "left", .y = "right", .out = &w };
    const edits = try changes(a, p.old, p.new);
    for (edits) |c| try p.display(c, 0);
    try std.testing.expectEqualStrings("2d1\n< x\n3a3\n> y\n", w.buffered());
}

test "repeated lines keep the first extending candidate" {
    var memory: [128 * 1024]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&memory);
    const a = storage.allocator();
    const repeated = Line{ .text = "same", .key = "same", .value = lineValue("same", 0), .fetch = "" };
    const old = Line{ .text = "x", .key = "x", .value = lineValue("x", 0), .fetch = "" };
    const new = Line{ .text = "y", .key = "y", .value = lineValue("y", 0), .fetch = "" };
    const middle: [400]Line = @splat(repeated);
    const edits = try changes(a, &([_]Line{old} ++ middle ++ [_]Line{old}), &([_]Line{new} ++ middle ++ [_]Line{new}));
    try std.testing.expectEqual(2, edits.len);
    try std.testing.expectEqual(401, edits[1].old.start);
}

// Line.text is clipped for diff's comparison. Keep the original bytes for
// copying selected ranges, including any unterminated final line.
fn offset(source: Str, rows: []const Line, i: usize) usize {
    return if (i == rows.len) source.len else @intFromPtr(rows[i].text.ptr) - @intFromPtr(source.ptr);
}

fn usage() u8 {
    std.debug.print("usage: idiff [-bw] file1 file2\n", .{});
    return 1;
}

pub fn interactive(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = argv;
    var blank: u8 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags) |c| switch (c) {
            'w' => blank = 'w',
            'b' => if (blank == 0) {
                blank = 'b';
            },
            else => return usage(),
        };
    }
    if (args.len != 2) return usage();
    var files: [2]Str = undefined;
    for (args, 0..) |path, i| {
        const info = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            std.debug.print("idiff: stat {s}: {s}\n", .{ path, if (err == error.FileNotFound) "No such file or directory" else @errorName(err) });
            return 1;
        };
        if (info.kind == .directory) {
            std.debug.print("idiff: {s} is a directory\n", .{path});
            return 1;
        }
        files[i] = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    }
    var ibuf: [4096]u8 = undefined;
    var ebuf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &ibuf);
    var errout: Io.File.Writer = .initStreaming(.stderr(), io, &ebuf);
    var result: Io.Writer.Allocating = .init(a);
    const old = try lines(a, files[0], blank);
    const new = try lines(a, files[1], blank);
    var pair = Pair{ .old = old, .new = new, .x = args[0], .y = args[1], .out = &errout.interface };
    var cursor: usize = 0;
    var remaining: u8 = 0;
    for (try changes(a, old, new)) |edit| {
        pair.out = &errout.interface;
        if (remaining == 0) try pair.display(edit, 'n');
        var choice = remaining;
        while (choice == 0) {
            try pair.out.writeAll("? ");
            try pair.out.flush();
            const answer = try input.interface.takeDelimiter('\n') orelse return 1;
            switch (if (answer.len > 0) answer[0] else @as(u8, 0)) {
                '<', '>', '=' => choice = answer[0],
                'q' => if (answer.len > 1 and std.mem.findScalar(u8, "<>=", answer[1]) != null) {
                    remaining = answer[1];
                    choice = remaining;
                } else try pair.out.writeAll("must be q<, q>, or q=\n"),
                '!' => {
                    _ = try @import("rc.zig").run(io, a, env, &.{ "-c", try a.dupeSentinel(u8, answer[1..], 0) }, out);
                    try out.flush();
                },
                else => try pair.out.writeAll("expect: <, >, =, q<, q>, q=, !cmd\n"),
            }
        }
        pair.out = &result.writer;
        const start = offset(files[0], old, edit.old.start);
        const end = offset(files[0], old, edit.old.end);
        try pair.out.writeAll(files[0][cursor..start]);
        switch (choice) {
            '<' => try pair.out.writeAll(files[0][start..end]),
            '>' => try pair.out.writeAll(files[1][offset(files[1], new, edit.new.start)..offset(files[1], new, edit.new.end)]),
            '=' => try pair.display(edit, 'n'),
            else => unreachable,
        }
        cursor = end;
    }
    try out.writeAll(result.written());
    try out.writeAll(files[0][cursor..]);
    return 0;
}

test "diff keeps malformed child names that format to directory references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.fixed(&.{});
    var d = Diff{ .io = std.testing.io, .alloc = a, .direct = &out, .out = Io.Writer.fixed(&.{}) };
    for ([_]Str{ "\xff", ".\xff", "..\xff" }) |name| {
        const full = (try d.pathname(a, "dir", name)).?;
        try std.testing.expectEqualStrings(name, full[4..]);
    }
}
