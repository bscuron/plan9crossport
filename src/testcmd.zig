const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Error = error{Syntax};

fn syntax(msg: Str, arg: Str) Error {
    std.debug.print("test: {s}{s}\n", .{ msg, arg });
    return error.Syntax;
}

// Both strtol and strtoul use base zero. Keep the unparsed suffix for
// compound ages, and consume all digits even when the value saturates.
const Number = struct { value: u64, rest: Str };

fn number(s: Str, signed: bool) Number {
    var digits = std.mem.trimStart(u8, s, " \t\r\n\x0b\x0c");
    const neg = std.mem.startsWith(u8, digits, "-");
    if (neg or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var base: u8 = 10;
    if (digits.len != 0 and digits[0] == '0') {
        base = 8;
        if (digits.len >= 3 and (digits[1] == 'x' or digits[1] == 'X') and std.ascii.isHex(digits[2])) {
            base = 16;
            digits = digits[2..];
        }
    }
    const limit: u64 = if (signed) @as(u64, std.math.maxInt(i64)) + @as(u64, @intFromBool(neg)) else std.math.maxInt(u64);
    var value: u64 = 0;
    var overflow = false;
    var i: usize = 0;
    while (i < digits.len) : (i += 1) {
        const digit = std.fmt.charToDigit(digits[i], base) catch break;
        if (value > (limit - digit) / base) overflow = true;
        value = value *% base +% digit;
    }
    if (i == 0) return .{ .value = 0, .rest = s };
    if (overflow) value = limit;
    if (neg and (signed or !overflow)) value = -%value;
    return .{ .value = value, .rest = digits[i..] };
}

fn integer(s: Str) ?i32 {
    const n = number(s, true);
    return if (n.rest.len == 0) @bitCast(@as(u32, @truncate(n.value))) else null;
}

fn duration(text: Str) Error!u64 {
    var rest = text;
    var seconds: u64 = 0;
    while (rest.len > 0) {
        const n = number(rest, false);
        // A trailing unsuffixed value replaces the earlier terms.
        if (n.rest.len == 0) return n.value;
        const scale: u64 = switch (n.rest[0]) {
            'y' => 360 * 86400,
            'M' => 30 * 86400,
            'd' => 86400,
            'h' => 3600,
            'm' => 60,
            's' => 1,
            else => return syntax("bad time syntax, ", text),
        };
        seconds +%= n.value *% scale;
        rest = n.rest[1..];
    }
    return seconds;
}

// test -t compares the descriptor with /dev/cons, not the host tty.
// Use raw calls because an arbitrary user-supplied fd may be closed.
fn isCons(fd: i32) bool {
    if (fd < 0) return false;
    const S = std.posix.S;
    switch (@import("builtin").os.tag) {
        .linux => {
            const linux = std.os.linux;
            var a: linux.Statx = undefined;
            var b: linux.Statx = undefined;
            const fields = linux.STATX{ .TYPE = true, .INO = true };
            if (linux.statx(linux.AT.FDCWD, "/dev/cons", 0, fields, &a) != 0 or
                linux.statx(fd, "", linux.AT.EMPTY_PATH, fields, &b) != 0) return false;
            if (!a.mask.TYPE or !b.mask.TYPE or a.mode & S.IFMT != b.mode & S.IFMT) return false;
            if (S.ISCHR(a.mode) or S.ISBLK(a.mode)) return a.rdev_major == b.rdev_major and a.rdev_minor == b.rdev_minor;
            return a.mask.INO and b.mask.INO and a.ino == b.ino;
        },
        .openbsd, .freebsd, .netbsd, .dragonfly, .macos => {
            var a: std.c.Stat = undefined;
            var b: std.c.Stat = undefined;
            if (std.c.fstatat(std.posix.AT.FDCWD, "/dev/cons", &a, 0) != 0 or std.c.fstat(fd, &b) != 0) return false;
            if (a.mode & S.IFMT != b.mode & S.IFMT) return false;
            return if (S.ISCHR(a.mode) or S.ISBLK(a.mode)) a.rdev == b.rdev else a.ino == b.ino;
        },
        else => return false,
    }
}

const Parser = struct {
    io: Io,
    args: Args,

    fn take(p: *Parser) Error!Str {
        if (p.args.len == 0) return syntax("argument expected", "");
        const s = p.args[0];
        p.args = p.args[1..];
        return s;
    }

    fn accept(p: *Parser, token: Str) bool {
        if (p.args.len == 0 or !eq(p.args[0], token)) return false;
        p.args = p.args[1..];
        return true;
    }

    fn expression(p: *Parser, depth: usize) Error!bool {
        if (depth > 128) return syntax("expression too deep", "");
        while (true) {
            const yes = try p.conjunction(depth);
            if (!p.accept("-o") or yes) return yes;
        }
    }

    fn conjunction(p: *Parser, depth: usize) Error!bool {
        while (true) {
            var invert = false;
            while (p.accept("!")) invert = !invert;
            const yes = (try p.atom(depth)) != invert;
            if (!p.accept("-a") or !yes) return yes;
        }
    }

    fn stat(p: *Parser, name: Str) ?Io.File.Stat {
        return @import("metadata.zig").stat(p.io, Io.Dir.cwd(), name) catch null;
    }

    fn mtime(p: *Parser, name: Str) ?u64 {
        return @bitCast((p.stat(name) orelse return null).mtime.toSeconds());
    }

    fn atom(p: *Parser, depth: usize) Error!bool {
        const a = try p.take();
        if (eq(a, "(")) {
            const v = try p.expression(depth + 1);
            if (!eq(try p.take(), ")")) return syntax(") expected", "");
            return v;
        }
        if (a.len == 2 and a[0] == '-') switch (a[1]) {
            'n', 'z' => return ((try p.take()).len == 0) == (a[1] == 'z'),
            'c', 'b', 'u', 'g' => return false,
            't' => {
                const fd = if (p.args.len == 0) 1 else integer(try p.take()) orelse return syntax("not a valid file descriptor number ", "");
                return isCons(fd);
            },
            'e', 'r', 'w', 'x' => {
                Io.Dir.cwd().access(p.io, try p.take(), .{ .read = a[1] == 'r', .write = a[1] == 'w', .execute = a[1] == 'x' }) catch return false;
                return true;
            },
            'f', 'd', 's', 'A', 'L', 'T' => {
                const st = p.stat(try p.take()) orelse return false;
                return switch (a[1]) {
                    'f' => st.kind != .directory,
                    'd' => st.kind == .directory,
                    's' => st.size > 0,
                    else => false,
                };
            },
            else => {},
        };
        if (p.args.len == 0) return a.len != 0;
        const op = try p.take();
        if (eq(op, "=") or eq(op, "!=")) return eq(a, try p.take()) == eq(op, "=");
        if (eq(op, "-older") or eq(op, "-ot") or eq(op, "-nt")) {
            const b = try p.take();
            const left = p.mtime(a) orelse return false;
            if (eq(op, "-older")) return left +% try duration(b) < @as(u64, @bitCast(Io.Timestamp.now(p.io, .real).toSeconds()));
            const right = p.mtime(b) orelse return false;
            return if (eq(op, "-nt")) left > right else left < right;
        }
        const x = integer(a) orelse return syntax("unexpected operator/operand: ", op);
        if (p.args.len == 0) return syntax("unknown operator ", op);
        const y = integer(try p.take()) orelse return syntax("unknown operator ", op);
        if (eq(op, "-eq")) return x == y;
        if (eq(op, "-ne")) return x != y;
        if (eq(op, "-lt")) return x < y;
        if (eq(op, "-le")) return x <= y;
        if (eq(op, "-gt")) return x > y;
        if (eq(op, "-ge")) return x >= y;
        return syntax("unknown operator ", op);
    }
};

pub fn run(io: Io, args: Args) u8 {
    if (args.len == 0) return 1;
    var p = Parser{ .io = io, .args = args };
    return @intFromBool(!(p.expression(0) catch false));
}

test "expression precedence, negation and base zero" {
    try std.testing.expectEqual(0, run(std.testing.io, &.{ "!", "(", "010", "-gt", "0x8", ")", "-a", "-z", "" }));
    try std.testing.expectEqual(1, run(std.testing.io, &.{ "-z", "x", "-o", "-n", "a", "-a", "-z", "b" }));
    try std.testing.expectEqual(90000, try duration("1d1h"));
}

test "test base-zero ages and saturated long conversion" {
    try std.testing.expectEqual(16 * 60 + 8, try duration("0x10m010s"));
    try std.testing.expectEqual(3, try duration("1d+3"));
    try std.testing.expectEqual(std.math.maxInt(u64), try duration("-1s"));
    try std.testing.expectEqual(@as(?i32, -1), integer("9223372036854775808"));
    try std.testing.expectEqual(@as(?i32, 0), integer("-9223372036854775809"));
    try std.testing.expectEqual(@as(?i32, null), integer("08"));
    try std.testing.expectEqual(@as(?i32, 16), integer("\x0b+0x10"));
}

test "test distinguishes directory lengths and symlinks from their targets" {
    const t = std.testing;
    try t.expectEqual(1, run(t.io, &.{ "-s", "." }));
    if (@import("builtin").os.tag == .windows) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(t.io, ".", "dir", .{ .is_directory = true });
    try tmp.dir.symLink(t.io, "missing", "broken", .{});
    for ([_]Str{ "dir", "broken" }) |name| {
        const path = try std.fs.path.joinZ(t.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
        defer t.allocator.free(path);
        try t.expectEqual(0, run(t.io, &.{ "-f", path }));
        try t.expectEqual(0, run(t.io, &.{ "-s", path }));
        try t.expectEqual(1, run(t.io, &.{ "-d", path }));
    }
}

test "test -t rejects unavailable descriptors" {
    try std.testing.expectEqual(1, run(std.testing.io, &.{ "-t", "-1" }));
    try std.testing.expectEqual(1, run(std.testing.io, &.{ "-t", "2147483647" }));
}
