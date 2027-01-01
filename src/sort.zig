const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);

fn reject(comptime format: []const u8, args: anytype) error{Reported} {
    std.debug.print("sort: " ++ format ++ "\n", args);
    return error.Reported;
}

const Flags = packed struct {
    // Preserve the original option bit positions for diagnostics.
    right: bool = false,
    left: bool = false,
    directory: bool = false,
    fold: bool = false,
    exponent: bool = false,
    ascii: bool = false,
    month: bool = false,
    numeric: bool = false,
    reverse: bool = false,
    spaces: bool = false,

    fn validate(f: Flags) !void {
        const numbers = f.numeric or f.exponent;
        const text = f.directory or f.fold or f.ascii or f.spaces;
        if ((numbers and (text or f.month)) or (text and f.month) or
            (f.reverse and f.spaces and !f.directory and !f.fold and !f.ascii))
            return reject("illegal combination of flags: {x}", .{@as(u10, @bitCast(f))});
    }

    fn set(f: *Flags, c: u8, end: bool) !void {
        switch (c) {
            'b' => if (end) {
                f.right = true;
            } else {
                f.left = true;
            },
            'r' => f.reverse = true,
            'd' => f.directory = true,
            'f' => f.fold = true,
            'g' => f.exponent = true,
            'n' => f.numeric = true,
            'M' => f.month = true,
            'i' => f.ascii = true,
            'w' => f.spaces = true,
            else => return error.InvalidOption,
        }
    }

    fn mapped(f: Flags, c: u21) ?u21 {
        if (f.ascii and (c < 32 or c > 126)) return null;
        if (c < 128) {
            const b: u8 = @intCast(c);
            if ((f.spaces and blank(b)) or (f.directory and !blank(b) and !std.ascii.isAlphanumeric(b))) return null;
            return if (f.fold) std.ascii.toUpper(b) else c;
        }
        const latin = "AAAAAAACEEEEIIIIDNOOOOO\x00OUUUUY\x00\x00";
        const replacement = if (c >= 0xc0 and c <= 0xff) latin[(c - 0xc0) % 32] else 0;
        if (f.directory and replacement == 0) return null;
        return if (f.fold and replacement != 0) replacement else c;
    }

    fn printMap(f: Flags) void {
        if (!f.month and !f.directory and !f.ascii and !f.spaces and !f.fold) return;
        var bytes: [16 * 50]u8 = undefined;
        var out = Io.Writer.fixed(&bytes);
        for (0..256) |i| {
            if (i % 16 == 0) out.writeByte('\t') catch unreachable;
            const b: u8 = @intCast(i);
            const value: u8 = if (f.month) blk: {
                if (blank(b)) break :blk 0;
                break :blk if (std.ascii.isAlphabetic(b)) std.ascii.toUpper(b) else 1;
            } else if (f.mapped(b)) |c| blk: {
                const byte: u8 = @intCast(c);
                break :blk if (f.reverse and b > 0 and b < 128) ~byte else byte;
            } else 0;
            out.print(" {x:0>2}", .{value}) catch unreachable;
            if (i % 16 == 15) out.writeByte('\n') catch unreachable;
        }
        std.debug.print("{s}", .{out.buffered()});
    }

    fn print(f: Flags, prefix: Str) void {
        const values = [_]bool{ f.right, f.directory, f.fold, f.exponent, f.ascii, f.month, f.numeric, f.reverse, f.spaces };
        for (values, "bdfgiMnrw") |yes, c| if (yes) {
            std.debug.print("{s}{c}", .{ prefix, c });
        };
    }

    // skip can place the end inside a rune. The mapped key builders
    // test the byte limit before decoding a whole rune from the line.
    fn add(f: Flags, a: Allocator, key: *List, suffix: Str, limit: usize) !void {
        const text = suffix[0..limit];
        if (f.numeric or f.exponent) return numericKey(a, key, text, f);
        const start = key.items.len;
        if (f.month) {
            var month: [3]u8 = undefined;
            var used: usize = 0;
            var i: usize = 0;
            while (i < limit) {
                const r = utf.decode(suffix[i..]).?;
                i += r.width;
                if (r.value == ' ' or r.value == '\t') continue;
                month[used] = if (r.value < 128) std.ascii.toUpper(@intCast(r.value)) else 1;
                used += 1;
                if (used == 3) {
                    var n: u8 = 9;
                    for ([_]Str{ "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" }, 10..) |name, index| {
                        if (std.mem.eql(u8, name, &month)) n = @intCast(index);
                    }
                    try key.append(a, n);
                    break;
                }
            }
        } else if (f.directory or f.fold or f.ascii or f.spaces) {
            var i: usize = 0;
            while (i < limit) {
                const r = utf.decode(suffix[i..]).?;
                i += r.width;
                const c = f.mapped(r.value) orelse continue;
                var buf: [4]u8 = undefined;
                const n = try std.unicode.wtf8Encode(c, &buf);
                try key.appendSlice(a, buf[0..n]);
            }
        } else try key.appendSlice(a, text);
        try key.append(a, 0);
        if (f.reverse) for (key.items[start..]) |*b| {
            b.* = ~b.*;
        };
    }
};

// Numeric keys use a sign byte, biased decimal point and significant
// digits, preserving precision even for very long integers.
fn numericKey(a: Allocator, key: *List, text: Str, f: Flags) !void {
    var s = std.mem.trimStart(u8, text, " \t");
    var negative = f.reverse;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        if (s[0] == '-') negative = !negative;
        s = std.mem.trimStart(u8, s[1..], " \t");
    }
    const start = key.items.len;
    try key.appendSlice(a, &.{ 0, 0, 0 });
    var dot = false;
    var point: u16 = 0x4040;
    var significant = false;
    for (s, 0..) |c, i| {
        if (c == '.' and !dot) {
            dot = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) {
            if (f.exponent and (c == 'e' or c == 'E')) {
                var tail = s[i + 1 ..];
                const neg = tail.len != 0 and tail[0] == '-';
                if (neg or (tail.len != 0 and tail[0] == '+')) tail = tail[1..];
                var exp: u16 = 0;
                for (tail) |digit| {
                    if (!std.ascii.isDigit(digit)) break;
                    exp = exp *% 10 +% (digit - '0');
                }
                point = if (neg) point -% exp else point +% exp;
            }
            break;
        }
        if (c == '0' and !significant) {
            if (dot) point -%= 1;
            continue;
        }
        significant = true;
        if (!dot) point +%= 1;
        try key.append(a, c);
    }
    if (!significant) {
        key.items.len = start + 2;
        key.items[start] = 0x20;
        return;
    }
    while (key.items[key.items.len - 1] == '0') key.items.len -= 1;
    try key.append(a, 0);
    key.items[start] = if (negative) 0x10 else 0x30;
    std.mem.writeInt(u16, key.items[start + 1 ..][0..2], point, .big);
    if (negative) for (key.items[start + 1 ..]) |*b| {
        b.* = ~b.*;
    };
}

fn blank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn unknownOption(comptime prefix: Str, c: u8) error{Reported} {
    // doargs and dofield print one signed char with lib9's %C.
    return reject("unknown option: " ++ prefix ++ "{u}", .{@as(u21, if (c < 128) c else 0xfffd)});
}

const Position = struct {
    field: i32 = -1,
    char: i32 = -1,

    fn print(p: Position, sign: u8) void {
        std.debug.print(" {c}", .{sign});
        if (p.field >= 0) std.debug.print("{d}", .{p.field}) else std.debug.print("*", .{});
        if (p.char >= 0) std.debug.print(".{d}", .{p.char}) else std.debug.print(".*", .{});
    }

    fn parse(value: Str, posix: bool, end: bool, flags: *Flags) !Position {
        var rest = value;
        var pos = Position{};
        pos.field = try number(&rest, posix, "field");
        if (rest.len != 0 and rest[0] == '.') {
            rest = rest[1..];
            pos.char = try number(&rest, posix and !end, "character");
        }
        if (end and posix and pos.char <= 0) pos.field +%= 1;
        for (rest) |c| flags.set(c, end) catch return unknownOption("field.", c);
        return pos;
    }

    fn number(rest: *Str, one_based: bool, comptime kind: Str) !i32 {
        if (rest.len == 0 or !std.ascii.isDigit(rest.*[0])) return -1;
        // dofield checks the sign only after decimal accumulation and
        // adjustment to zero-based offsets, both in a C int.
        var value: i32 = 0;
        while (rest.len != 0 and std.ascii.isDigit(rest.*[0])) {
            value = value *% 10 +% (rest.*[0] - '0');
            rest.* = rest.*[1..];
        }
        if (one_based) value -%= 1;
        if (value < 0) return reject(kind ++ " offset must be positive", .{});
        return value;
    }

    fn offset(p: Position, line: Str, sep: ?u21, end: bool, trim: bool) usize {
        if (end and p.field < 0) return line.len;
        var i: usize = 0;
        const fields: usize = @intCast(@max(0, p.field));
        for (0..fields) |n| {
            if (i == line.len) return i;
            if (sep) |s| {
                const advance = !end or n + 1 != fields;
                if (s < 128) {
                    i += std.mem.findScalar(u8, line[i..], @intCast(s)) orelse return line.len;
                    if (advance) i += 1;
                } else {
                    // chartorune maps each malformed byte to Runeerror,
                    // which is itself a valid -t separator.
                    while (utf.decode(line[i..])) |r| {
                        if (r.value == s) {
                            if (advance) i += r.width;
                            break;
                        }
                        i += r.width;
                    } else return line.len;
                }
            } else {
                while (i < line.len and blank(line[i])) i += 1;
                while (i < line.len and !blank(line[i])) i += 1;
            }
        }
        // With a multibyte separator, skip reads the current rune and
        // backs up just one byte before applying the character offset.
        if (sep != null and sep.? >= 128 and i < line.len)
            i += utf.decode(line[i..]).?.width - 1;
        if (trim) while (i < line.len and blank(line[i])) {
            i += 1;
        };
        for (0..@as(usize, @intCast(@max(0, p.char)))) |_| i += (utf.decode(line[i..]) orelse break).width;
        return i;
    }
};

const Field = struct {
    start: Position = .{},
    end: Position = .{},
    flags: Flags = .{},
};

const Options = struct {
    flags: Flags = .{},
    fields: std.ArrayList(Field) = .empty,
    files: std.ArrayList(Str) = .empty,
    unique: bool = false,
    check: bool = false,
    verbose: bool = false,
    sep: ?u21 = null,
    output: ?Str = null,
    tmp: Str,
    explicit_tmp: bool = false,
    limit: i64 = 500000,

    fn newField(o: *Options, a: Allocator) !void {
        if (o.fields.items.len >= 19) return reject("too many fields specified", .{});
        try o.fields.append(a, .{});
    }

    fn parse(o: *Options, a: Allocator, argv: Args) !void {
        var args = argv;
        var plus = false;
        var options = true;
        while (args.len != 0) {
            const arg = args[0];
            args = args[1..];
            if (options and std.mem.eql(u8, arg, "+")) return unknownOption("+", 0);
            if (!options or arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) {
                if (std.mem.eql(u8, arg, "-")) options = false;
                try o.files.append(a, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                options = false;
                continue;
            }
            if (arg[0] == '+' or std.ascii.isDigit(arg[1]) or arg[1] == '.') {
                const end = arg[0] == '-';
                if (!end and !std.ascii.isDigit(arg[1]) and arg[1] != '.') return unknownOption("+", arg[1]);
                if (!end or !plus) try o.newField(a);
                const field = &o.fields.items[o.fields.items.len - 1];
                const pos = try Position.parse(arg[1..], false, end, &field.flags);
                if (end) field.end = pos else field.start = pos;
                plus = !end;
                continue;
            }
            var flags: Str = arg[1..];
            while (flags.len != 0) {
                const c = flags[0];
                flags = flags[1..];
                switch (c) {
                    'u' => o.unique = true,
                    'c' => o.check = true,
                    'm' => {},
                    'v' => o.verbose = true,
                    'T', 'o', 'l', 'k', 't' => {
                        const value = if (flags.len == 0) blk: {
                            if (args.len == 0) break;
                            const v = args[0];
                            args = args[1..];
                            break :blk v;
                        } else blk: {
                            const n = if (c == 't') utf.decode(flags).?.width else flags.len;
                            const v = flags[0..n];
                            flags = flags[n..];
                            break :blk v;
                        };
                        switch (c) {
                            'T' => {
                                o.tmp = value;
                                o.explicit_tmp = true;
                            },
                            'o' => o.output = value,
                            'l' => o.limit = @import("strtol.zig").atol(value),
                            't' => {
                                const r = utf.decode(value) orelse {
                                    o.sep = null;
                                    continue;
                                };
                                if (r.value == '\n') {
                                    std.debug.print("aw come on, rob\n", .{});
                                    return error.Reported;
                                }
                                o.sep = r.value;
                            },
                            'k' => {
                                try o.newField(a);
                                const field = &o.fields.items[o.fields.items.len - 1];
                                var it = std.mem.splitScalar(u8, value, ',');
                                field.start = try Position.parse(it.next().?, true, false, &field.flags);
                                if (it.index != null) field.end = try Position.parse(it.rest(), true, true, &field.flags);
                                plus = false;
                            },
                            else => unreachable,
                        }
                    },
                    else => {
                        if (std.mem.findScalar(u8, "Mbdfginrw", c) == null) return unknownOption("-", c);
                        if (o.fields.items.len > 0) std.debug.print("sort: global field set after -k\n", .{});
                        try o.flags.set(c, true);
                    },
                }
            }
        }
        try o.flags.validate();
        if (o.verbose) o.flags.printMap();
        for (o.fields.items) |*field| {
            if (std.meta.eql(field.flags, Flags{})) {
                field.flags = o.flags;
                field.flags.left = o.flags.right;
            }
            try field.flags.validate();
            if (o.verbose) field.flags.printMap();
        }
        if (o.check and o.files.items.len > 1) return reject("-c can have at most one input file", .{});
        if (o.files.items.len == 0) try o.files.append(a, "-");
    }

    fn print(o: *const Options) void {
        std.debug.print("sort", .{});
        o.flags.print(" -");
        for (o.fields.items) |f| {
            f.start.print('+');
            if (f.flags.left) std.debug.print("b", .{});
            f.end.print('-');
            f.flags.print("");
        }
        if (o.check) std.debug.print(" -c", .{});
        if (o.unique) std.debug.print(" -u", .{});
        if (o.output) |path| std.debug.print(" -o {s}", .{path});
        if (o.limit != 500000) std.debug.print(" -l {d}", .{o.limit});
        std.debug.print("\n", .{});
    }

    fn key(o: *const Options, a: Allocator, line: Str) !Str {
        var k: List = .empty;
        for (o.fields.items) |field| {
            const start = field.start.offset(line, o.sep, false, field.flags.left);
            const end = field.end.offset(line, o.sep, true, field.flags.right);
            try field.flags.add(a, &k, line[start..], end -| start);
        }
        if (!o.unique or k.items.len == 0) try o.flags.add(a, &k, line, line.len);
        if (o.verbose) {
            std.debug.print("{s}\n", .{line});
            var buf: [4096]u8 = undefined;
            var w = Io.Writer.fixed(&buf);
            for (k.items) |byte| {
                if (w.end + 4 > buf.len) {
                    std.debug.print("{s}", .{w.buffered()});
                    w.end = 0;
                }
                w.print(" {x:0>2}", .{byte}) catch unreachable;
                if (byte == 0 or byte == 0xff) w.writeByte('\n') catch unreachable;
            }
            std.debug.print("{s}", .{w.buffered()});
        }
        return k.items;
    }
};

const Line = struct {
    text: Str,
    key: Str,

    fn less(_: void, x: Line, y: Line) bool {
        return std.mem.lessThan(u8, x.key, y.key);
    }

    fn read(r: *Io.Reader, a: Allocator, opts: *const Options) !?Line {
        var w = Io.Writer.Allocating.init(a);
        const n = try r.streamDelimiterEnding(&w.writer, '\n');
        if (r.bufferedLen() != 0) r.toss(1) else if (n == 0) return null else std.debug.print("sort: newline added\n", .{});
        const text = w.written();
        return .{ .text = text, .key = try opts.key(a, text) };
    }

    fn write(line: Line, w: *Io.Writer) !void {
        // Bwrite drains a full block only when another byte is needed.
        // Keep large lines from bypassing that boundary via writev.
        var rest = line.text;
        while (rest.len != 0) {
            if (w.end == w.buffer.len) try w.flush();
            const n = if (w.buffer.len == w.end) rest.len else @min(rest.len, w.buffer.len - w.end);
            try w.writeAll(rest[0..n]);
            rest = rest[n..];
        }
        if (w.end == w.buffer.len) try w.flush();
        try w.writeByte('\n');
    }
};

// The Plan 9 radix partition is deliberately unstable. With -u its
// permutation decides which record represents a group of equal keys.
fn sortLines(a: Allocator, lines: []Line) !void {
    const threshold = 14;
    const Partition = struct { items: []Line, depth: usize };
    var stack: std.ArrayList(Partition) = .empty;
    defer stack.deinit(a);
    try stack.append(a, .{ .items = lines, .depth = 0 });
    while (stack.pop()) |p| {
        if (p.items.len <= threshold) {
            std.mem.sort(Line, p.items, {}, Line.less);
            continue;
        }
        // Skip common prefixes without recursing on long identical keys.
        var depth = p.depth;
        const first = p.items[0].key;
        var limit = first.len;
        for (p.items[1..]) |line| {
            limit = @min(limit, line.key.len);
            var i = depth;
            while (i < limit and line.key[i] == first[i]) i += 1;
            limit = i;
            if (limit == depth) break;
        }
        depth = limit;
        var count: [257]usize = @splat(0);
        for (p.items) |line| {
            const bucket: usize = if (depth < line.key.len) line.key[depth] else 256;
            count[bucket] += 1;
        }

        // Bucket 256 holds completed keys, before the byte buckets.
        var cursor: [257]usize = undefined;
        cursor[256] = 0;
        var offset = count[256];
        for (count[0..256], 0..) |size, bucket| {
            cursor[bucket] = offset;
            if (size > 1) try stack.append(a, .{ .items = p.items[offset..][0..size], .depth = depth + 1 });
            offset += size;
        }
        for (0..256) |bucket| {
            while (count[bucket] != 0) {
                var line = p.items[cursor[bucket]];
                while (true) {
                    const target: usize = if (depth < line.key.len) line.key[depth] else 256;
                    std.mem.swap(Line, &line, &p.items[cursor[target]]);
                    cursor[target] += 1;
                    count[target] -= 1;
                    if (target == bucket) break;
                }
            }
        }
    }
}

const Temp = struct {
    path: Str,
    inode: Io.File.INode,

    fn check(t: Temp, info: Io.File.Stat) !void {
        if (info.kind != .file or info.inode != t.inode) return error.FileNotFound;
    }

    fn verify(t: Temp, io: Io) !void {
        try t.check(try Io.Dir.cwd().statFile(io, t.path, .{ .follow_symlinks = false }));
    }

    fn reopen(t: Temp, io: Io) !Io.File {
        try t.verify(io);
        const file = try Io.Dir.cwd().openFile(io, t.path, .{ .follow_symlinks = false });
        errdefer file.close(io);
        try t.check(try file.stat(io));
        return file;
    }
};
const merge_width = 10;
const Run = struct {
    reader: Io.File.Reader = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    head: ?Line = null,

    fn less(_: void, l: *Run, r: *Run) bool {
        return Line.less({}, l.head.?, r.head.?);
    }

    fn advance(r: *Run, o: *const Options) !void {
        _ = r.arena.reset(.retain_capacity);
        r.head = Line.read(&r.reader.interface, r.arena.allocator(), o) catch |err| switch (err) {
            error.ReadFailed => null,
            else => return err,
        };
    }
};

// As in sort.c each spill or intermediate merge has its own file and
// independent write limits. Only the current merge batch stays open.
const Sorter = struct {
    io: Io,
    alloc: Allocator,
    o: *const Options,
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,
    runs: std.ArrayList(Temp) = .empty,

    fn deinit(s: *Sorter) void {
        s.arena.deinit();
        s.lines.deinit(s.alloc);
        for (s.runs.items) |run_file| {
            defer s.alloc.free(run_file.path);
            run_file.verify(s.io) catch continue;
            Io.Dir.cwd().deleteFile(s.io, run_file.path) catch {};
        }
        s.runs.deinit(s.alloc);
    }

    fn createTemp(s: *Sorter) !Io.File {
        try s.runs.ensureUnusedCapacity(s.alloc, 1);
        const dir = s.o.tmp;
        if (s.o.explicit_tmp and dir.len >= 80) {
            std.debug.print("temp file directory name is too long: {f}\n", .{utf.fmtString(dir)});
            return error.Reported;
        }
        const pid = switch (@import("builtin").os.tag) {
            .windows => std.os.windows.GetCurrentProcessId(),
            .linux => std.os.linux.getpid(),
            else => std.c.getpid(),
        };
        // Preserve the name in sort.c's diagnostics. On collision use a
        // fresh name and never truncate or unlink another process's file.
        for (0..2) |attempt| {
            const path = if (attempt == 0)
                try std.fmt.allocPrint(s.alloc, "{s}/sort.{d:0>4}.{d:0>4}", .{ dir, @as(u32, @intCast(@mod(pid, 10000))), s.runs.items.len })
            else blk: {
                var random: [16]u8 = undefined;
                s.io.random(&random);
                break :blk try std.fmt.allocPrint(s.alloc, "{s}/sort-{x}.tmp", .{ dir, random });
            };
            const file = Io.Dir.cwd().createFile(s.io, path, .{
                // Identity checks below inspect this same handle before
                // closing it. Windows requires attribute read access.
                .read = @import("builtin").os.tag == .windows,
                .exclusive = true,
                .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
            }) catch |err| {
                defer s.alloc.free(path);
                if (err == error.PathAlreadyExists and attempt == 0) continue;
                return reject("create {f}: {s}", .{ utf.fmtString(path), @import("metadata.zig").errorText(err) });
            };
            errdefer {
                file.close(s.io);
                Io.Dir.cwd().deleteFile(s.io, path) catch {};
                s.alloc.free(path);
            }
            s.runs.appendAssumeCapacity(.{ .path = path, .inode = (try file.stat(s.io)).inode });
            return file;
        }
        unreachable;
    }

    fn spill(s: *Sorter) !void {
        // With -l0, sort.c spills an empty run before the first line.
        // Its position counts toward the ten-way merge boundary.
        const file = try s.createTemp();
        defer file.close(s.io);
        var buf: [8192]u8 = undefined;
        var writer = file.writerStreaming(s.io, &buf);
        try sortLines(s.alloc, s.lines.items);
        for (s.lines.items) |line| try line.write(&writer.interface);
        // tempout ignores Bterm failure. A truncated last line will
        // be diagnosed and terminated by newline when the run reopens.
        writer.interface.flush() catch {};
        s.lines.clearRetainingCapacity();
        // Avoid retaining two whole runs while alternating arenas.
        _ = s.arena.reset(.{ .retain_with_limit = 64 * 1024 });
    }

    // As in sort.c, merge the earliest ten runs and enqueue their
    // result at the end until all remaining runs fit in one pass. The
    // queue holds only names and identities, keeping cursor memory bounded.
    fn merge(s: *Sorter, out: *Io.Writer) !void {
        var first: usize = 0;
        while (s.runs.items.len - first > merge_width) : (first += merge_width) {
            const file = try s.createTemp();
            defer file.close(s.io);
            var buf: [8192]u8 = undefined;
            var writer = file.writerStreaming(s.io, &buf);
            try s.mergeBatch(s.runs.items[first..][0..merge_width], &writer.interface);
            writer.interface.flush() catch {};
        }
        try s.mergeBatch(s.runs.items[first..], out);
    }

    fn mergeBatch(s: *Sorter, files: []const Temp, out: *Io.Writer) !void {
        var buffers: [merge_width][8192]u8 = undefined;
        var runs: [merge_width]Run = undefined;
        var order: [merge_width]*Run = undefined;
        var ready: usize = 0;
        var count: usize = 0;
        defer for (runs[0..ready]) |*r| {
            r.reader.file.close(s.io);
            r.arena.deinit();
        };
        for (files, 0..) |temp, i| {
            const file = temp.reopen(s.io) catch |err|
                return reject("reopen {f}: {s}", .{ utf.fmtString(temp.path), @import("metadata.zig").errorText(err) });
            const r = &runs[i];
            r.* = .{
                .reader = file.readerStreaming(s.io, &buffers[i]),
                .arena = std.heap.ArenaAllocator.init(s.alloc),
            };
            ready += 1;
            try r.advance(s.o);
            if (r.head != null) {
                order[count] = r;
                count += 1;
            }
        }
        var last: List = .empty;
        defer last.deinit(s.alloc);
        while (count != 0) {
            std.mem.sort(*Run, order[0..count], {}, Run.less);
            const r = order[0];
            const line = r.head.?;
            if (!s.o.unique or !std.mem.eql(u8, line.key, last.items)) {
                try line.write(out);
                if (s.o.unique) {
                    last.clearRetainingCapacity();
                    try last.appendSlice(s.alloc, line.key);
                }
            }
            try r.advance(s.o);
            if (r.head == null) {
                // The reference replaces the exhausted head with the last
                // cursor. This order matters when -u suppresses equal keys.
                count -= 1;
                order[0] = order[count];
            }
        }
    }

    fn input(s: *Sorter, r: *Io.Reader) !bool {
        // dofile allocates its line pointer array after opening an
        // input and only when sorting, never for a check-only pass.
        if (!s.o.check and s.o.limit < 0) return reject("out of memory", .{});
        var prev: List = .empty;
        defer prev.deinit(s.alloc);
        // sort.c builds the next line's key before trying the first
        // spill. Keep it alive while resetting the previous run's arena.
        var next = std.heap.ArenaAllocator.init(s.alloc);
        defer next.deinit();
        while (true) {
            const full = !s.o.check and s.lines.items.len >= s.o.limit;
            const line = try Line.read(r, if (full) next.allocator() else s.arena.allocator(), s.o) orelse break;
            if (full) {
                try s.spill();
                std.mem.swap(std.heap.ArenaAllocator, &s.arena, &next);
            }
            if (!s.o.check) {
                try s.lines.append(s.alloc, line);
                continue;
            }
            const order = std.mem.order(u8, prev.items, line.key);
            if (order == .gt or (s.o.unique and order == .eq)) return false;
            prev.clearRetainingCapacity();
            try prev.appendSlice(s.alloc, line.key);
            _ = s.arena.reset(.retain_capacity);
        }
        return true;
    }

    fn finish(s: *Sorter, w: *Io.Writer) !u8 {
        // lineout exits silently on Bwrite failure. main ignores the
        // result of Bterm, including a short final block write.
        s.output(w) catch |err| {
            if (err == error.Reported) return 1;
            if (err != error.WriteFailed) return err;
            w.end = 0;
            return 1;
        };
        w.flush() catch {
            w.end = 0;
        };
        return 0;
    }

    fn output(s: *Sorter, w: *Io.Writer) !void {
        if (s.runs.items.len != 0) {
            try s.spill();
            return s.merge(w);
        }
        try sortLines(s.alloc, s.lines.items);
        var prev: Str = "";
        for (s.lines.items) |line| {
            if (s.o.unique and std.mem.eql(u8, line.key, prev)) continue;
            try line.write(w);
            prev = line.key;
        }
    }
};

pub fn run(io: Io, alloc: Allocator, tmp: Str, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var opts = Options{ .tmp = tmp };
    opts.parse(arena.allocator(), args) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (err == error.Reported) return 1;
        std.debug.print("sort: invalid option or field\n", .{});
        return 1;
    };
    if (opts.verbose) opts.print();
    var sorter = Sorter{ .io = io, .alloc = alloc, .o = &opts, .arena = std.heap.ArenaAllocator.init(alloc) };
    defer sorter.deinit();
    var buf: [16384]u8 = undefined;
    for (opts.files.items) |path| {
        const stdin = std.mem.eql(u8, path, "-");
        const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            std.debug.print("sort: open {f}: {s}\n", .{ utf.fmtString(path), @import("metadata.zig").errorText(err) });
            return 1;
        };
        defer if (!stdin) file.close(io);
        var reader = file.readerStreaming(io, &buf);
        const ordered = sorter.input(&reader.interface) catch |err| {
            if (err == error.Reported or err == error.WriteFailed) return 1;
            // Brdline sees an open directory as an empty input.
            if (err == error.ReadFailed and (reader.err orelse return err) == error.IsDir) continue;
            return err;
        };
        if (!ordered) {
            std.debug.print("sort: -c file not in sort\n", .{});
            return 1;
        }
    }
    if (opts.check) return 0;
    if (opts.verbose) std.debug.print("=========\n", .{});
    if (opts.output) |path| {
        const file = Io.Dir.cwd().createFile(io, path, .{}) catch |err| {
            std.debug.print("sort: create {f}: {s}\n", .{ utf.fmtString(path), @import("metadata.zig").errorText(err) });
            return 1;
        };
        defer file.close(io);
        var writer = file.writerStreaming(io, buf[0..8192]);
        return sorter.finish(&writer.interface);
    }
    return sorter.finish(out);
}

test "sort numeric keys retain precision and honor exponent signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = Options{ .flags = .{ .exponent = true }, .tmp = "." };
    var prev: Str = "";
    for ([_]Str{ "-10000", "-1.001", "-.002", "0", "1e-20", "999999999999999999", "1000000000000000000" }) |number| {
        const key = try o.key(arena.allocator(), number);
        try std.testing.expect(std.mem.lessThan(u8, prev, key));
        prev = key;
    }
}

test "sort external merge suppresses duplicate selected keys across runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o = Options{ .tmp = "." };
    try o.parse(arena.allocator(), &.{ "-u", "-l2", "-t:", "-k2,2n" });
    var s = Sorter{ .io = std.testing.io, .alloc = std.testing.allocator, .o = &o, .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer s.deinit();
    var r = Io.Reader.fixed("x:21\ny:2\nz:2\na:-1\n");
    try std.testing.expect(try s.input(&r));
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try s.output(&w);
    try std.testing.expectEqualStrings("a:-1\nz:2\nx:21\n", w.buffered());
}

test "sort radix partition skips long identical prefixes" {
    const key: [65536]u8 = @splat('a');
    var records: [30]Line = @splat(.{ .text = "equal", .key = &key });
    records[0] = .{ .text = "last", .key = &key ++ "b" };
    records[9] = .{ .text = "middle", .key = &key ++ "a" };
    try sortLines(std.testing.allocator, &records);
    try std.testing.expectEqualStrings("equal", records[27].text);
    try std.testing.expectEqualStrings("middle", records[28].text);
    try std.testing.expectEqualStrings("last", records[29].text);
}

test "sort omitted end fields and wrapped field positions" {
    var flags = Flags{};
    const line = "abc de";
    const end = try Position.parse(".2", true, true, &flags);
    try std.testing.expectEqual(line.len, end.offset(line, null, true, false));
    const zero = try Position.parse(".0", true, true, &flags);
    try std.testing.expectEqual(0, zero.offset(line, null, true, false));
    const start = try Position.parse("4294967298", true, false, &flags);
    try std.testing.expectEqual(3, start.offset(line, null, false, false));
}

test "sort multibyte delimiter leaves cursor on the last byte of the rune" {
    const end = Position{ .field = 1 };
    try std.testing.expectEqual(2, end.offset("aλβ", 'λ', true, false));
    try std.testing.expectEqual(4, end.offset("aλβ", 'λ', false, false));
}

test "sort retains the initial empty run for a zero line limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o = Options{ .tmp = "." };
    try o.parse(arena.allocator(), &.{"-l09"});
    try std.testing.expectEqual(0, o.limit);
    var s = Sorter{ .io = std.testing.io, .alloc = std.testing.allocator, .o = &o, .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer s.deinit();
    var r = Io.Reader.fixed("only\n");
    try std.testing.expect(try s.input(&r));
    try std.testing.expectEqual(1, s.runs.items.len);
    try std.testing.expectEqual(0, (try Io.Dir.cwd().statFile(s.io, s.runs.items[0].path, .{})).size);
    var buf: [32]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try s.output(&w);
    try std.testing.expectEqualStrings("only\n", w.buffered());
}

test "sort decodes complete runes in month and mapped field keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const months = Options{ .tmp = ".", .flags = .{ .month = true } };
    try std.testing.expectEqualStrings("\x00", try months.key(a, "漢字"));
    try std.testing.expectEqualStrings("\x09\x00", try months.key(a, "漢字月"));
    var fields = Options{ .tmp = "." };
    try fields.parse(a, &.{ "-tλ", "-u", "-k1,1f" });
    try std.testing.expectEqualStrings("Aλ\x00", try fields.key(a, "aλb"));
    const second = Position{ .field = 1 };
    try std.testing.expectEqual(2, second.offset("a\xffb", 0xfffd, false, false));
}

test "sort line write handles a full fixed writer" {
    var buf: [2]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    const line = Line{ .text = "abc", .key = "abc" };
    try std.testing.expectError(error.WriteFailed, line.write(&writer));
}
